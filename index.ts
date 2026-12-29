// Supabase Edge Function: verify-payment (EasyPaisa-only online gateway)
// Dual-mode secure payment verification:
//   Mode A — Authenticated Admin Action:
//     Verifies EasyPaisa reference, Bank Transfer reference, or COD cash collection
//     and updates public.transactions + public.orders.payment_status (never fulfillment status).
//   Mode B — Signed EasyPaisa Webhook / IPN Callback:
//     Verifies HMAC-SHA256 signature with constant-time comparison, checks authoritative PKR amount,
//     enforces idempotency via webhook_event_id + gateway_reference unique indexes, and records
//     verified payment via service_role-only RPC public.gateway_record_payment_verification.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.49.1';
import {
  assertNoSensitiveCardFields,
  buildCorsHeaders,
  computeEasyPaisaHash,
  getEasyPaisaConfigStatus,
  jsonResponse,
  sanitizeReference,
  timingSafeEqualHex,
} from '../_shared/paymentSecurity.ts';

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const webhookProvider = (url.searchParams.get('provider') || '').trim().toLowerCase();
  const isWebhookRequest = webhookProvider === 'easypaisa';
  const cors = buildCorsHeaders(req, isWebhookRequest);

  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed' }, 405, cors);
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL') || '';
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse({ error: 'Server environment is missing Supabase credentials.' }, 500, cors);
  }

  let body: Record<string, unknown>;
  try {
    const contentType = req.headers.get('content-type') || '';
    if (contentType.includes('application/x-www-form-urlencoded')) {
      const form = await req.formData();
      body = {};
      form.forEach((value, key) => {
        body[key] = typeof value === 'string' ? value : value.name;
      });
    } else {
      body = (await req.json()) as Record<string, unknown>;
    }
    assertNoSensitiveCardFields(body);
  } catch (err) {
    return jsonResponse(
      { error: err instanceof Error ? err.message : 'Invalid request payload.' },
      400,
      cors
    );
  }

  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // ---------------------------------------------------------------------------
  // MODE B: Signed EasyPaisa Webhook / IPN Callback
  // ---------------------------------------------------------------------------
  if (isWebhookRequest) {
    if (!getEasyPaisaConfigStatus()) {
      return jsonResponse({ error: 'EasyPaisa merchant hash key is not configured.' }, 503, cors);
    }

    const hashKey = Deno.env.get('EASYPAISA_HASH_KEY')!.trim();
    const stringFields: Record<string, string> = {};
    for (const [k, v] of Object.entries(body)) stringFields[k] = String(v ?? '');

    const receivedHash =
      stringFields.merchantHashedReq ||
      stringFields.hash ||
      req.headers.get('x-webhook-signature') ||
      '';
    const expectedHash = await computeEasyPaisaHash(stringFields, hashKey);
    if (!timingSafeEqualHex(receivedHash, expectedHash)) {
      return jsonResponse({ error: 'Invalid EasyPaisa signature.' }, 401, cors);
    }

    const orderNumber = String(stringFields.orderRefNum || stringFields.orderId || '').trim();
    const gatewayRef = sanitizeReference(
      stringFields.transactionId || stringFields.batchNumber || orderNumber
    );
    const txStatusRaw = String(stringFields.status || stringFields.responseCode || '').toUpperCase();
    const verifiedAmountPkr = Math.round(Number(stringFields.amount || 0));

    if (!orderNumber || !gatewayRef) {
      return jsonResponse({ error: 'Missing order reference or EasyPaisa transaction reference.' }, 400, cors);
    }

    const nextStatus =
      txStatusRaw === 'PAID' || txStatusRaw === '0000' || txStatusRaw === 'SUCCESS'
        ? 'Successful'
        : 'Failed';

    const { data: rpcData, error: rpcError } = await adminClient.rpc(
      'gateway_record_payment_verification',
      {
        p_order_number: orderNumber,
        p_payment_gateway: 'EasyPaisa',
        p_gateway_reference: gatewayRef,
        p_webhook_event_id: `easypaisa:${gatewayRef}:${txStatusRaw}`,
        p_new_status: nextStatus,
        p_amount_pkr: verifiedAmountPkr,
        p_notes: `EasyPaisa callback status ${txStatusRaw}`,
      }
    );

    if (rpcError) {
      return jsonResponse({ error: rpcError.message }, 400, cors);
    }
    return jsonResponse({ ok: true, provider: 'EasyPaisa', result: rpcData }, 200, cors);
  }

  // ---------------------------------------------------------------------------
  // MODE A: Authenticated Admin Verification (EasyPaisa / Bank Transfer / COD)
  // ---------------------------------------------------------------------------
  const authHeader = req.headers.get('authorization') || '';
  if (!authHeader.startsWith('Bearer ')) {
    return jsonResponse({ error: 'Administrator authentication required.' }, 401, cors);
  }

  const token = authHeader.slice(7).trim();
  const { data: userData, error: userErr } = await adminClient.auth.getUser(token);
  if (userErr || !userData.user) {
    return jsonResponse({ error: 'Invalid or expired session.' }, 401, cors);
  }

  const { data: profile, error: profileErr } = await adminClient
    .from('profiles')
    .select('role, email')
    .eq('id', userData.user.id)
    .maybeSingle();

  if (profileErr || profile?.role !== 'admin') {
    return jsonResponse({ error: 'Administrator privileges required.' }, 403, cors);
  }

  const transactionId = String(body.transactionId || '').trim();
  const newStatus = String(body.newStatus || '').trim();
  const gatewayReference = sanitizeReference(body.gatewayReference);
  const notes = String(body.notes || '').trim().slice(0, 500);

  if (!transactionId || !/^[0-9a-f-]{36}$/i.test(transactionId)) {
    return jsonResponse({ error: 'Valid transactionId (UUID) is required.' }, 400, cors);
  }
  if (!['Successful', 'Failed', 'Pending'].includes(newStatus)) {
    return jsonResponse(
      { error: 'Invalid status. Use Successful, Failed, or Pending (use Returns & Refunds for refunds).' },
      400,
      cors
    );
  }

  const { data: tx, error: txErr } = await adminClient
    .from('transactions')
    .select('*')
    .eq('id', transactionId)
    .maybeSingle();

  if (txErr || !tx) {
    return jsonResponse({ error: 'Transaction not found.' }, 404, cors);
  }

  if (tx.payment_status === 'Refunded' || tx.payment_status === 'Partially Refunded') {
    return jsonResponse({ error: 'Refunded transactions cannot be modified here.' }, 409, cors);
  }

  const effectiveRef = gatewayReference || String(tx.gateway_reference || '').trim();
  if (newStatus === 'Successful' && tx.payment_method === 'Bank Transfer' && !effectiveRef) {
    return jsonResponse(
      { error: 'A bank transfer transaction reference number is required to verify payment.' },
      400,
      cors
    );
  }
  if (
    newStatus === 'Successful' &&
    (tx.payment_method === 'EasyPaisa' || tx.payment_method === 'Card') &&
    !effectiveRef
  ) {
    return jsonResponse(
      { error: 'A verified EasyPaisa transaction reference is required to confirm payment.' },
      400,
      cors
    );
  }

  const orderPaymentStatus =
    newStatus === 'Successful'
      ? 'Paid'
      : newStatus === 'Failed'
        ? 'Failed'
        : tx.payment_method === 'COD'
          ? 'Pending on Delivery'
          : 'Pending Payment';

  const nextGateway =
    tx.payment_method === 'EasyPaisa' ? 'EasyPaisa' : tx.payment_gateway;

  const { data: updatedTx, error: updateTxErr } = await adminClient
    .from('transactions')
    .update({
      payment_status: newStatus,
      payment_gateway: nextGateway,
      gateway_reference: effectiveRef || null,
      verified_at: newStatus === 'Successful' ? new Date().toISOString() : tx.verified_at,
      confirmed_by: newStatus === 'Successful' ? userData.user.id : tx.confirmed_by,
      notes: notes || tx.notes || '',
      updated_at: new Date().toISOString(),
    })
    .eq('id', transactionId)
    .select('id, transaction_number, order_id, order_number, payment_status, gateway_reference, verified_at')
    .single();

  if (updateTxErr) {
    const isDuplicate = /unique|duplicate/i.test(updateTxErr.message);
    return jsonResponse(
      {
        error: isDuplicate
          ? 'This transaction reference has already been used for another order.'
          : updateTxErr.message,
      },
      isDuplicate ? 409 : 400,
      cors
    );
  }

  const { error: orderRpcErr } = await adminClient.rpc('gateway_sync_order_payment_status', {
    p_order_id: tx.order_id,
    p_payment_status: orderPaymentStatus,
    p_payment_provider: nextGateway,
    p_payment_reference: effectiveRef || null,
    p_verified: newStatus === 'Successful',
  });

  if (orderRpcErr) {
    return jsonResponse(
      {
        error: `Transaction updated, but order payment status sync failed: ${orderRpcErr.message}. Run supabase/migrations/005_gateway_verification_rpc.sql in Supabase SQL Editor.`,
      },
      500,
      cors
    );
  }

  await adminClient.from('admin_activity_logs').insert({
    admin_id: userData.user.id,
    admin_email: profile?.email || userData.user.email || '',
    action: `Transaction verified via Edge Function (${newStatus})`,
    category: 'transaction',
    related_record_id: updatedTx.transaction_number,
    summary: `Order ${updatedTx.order_number} payment status set to ${orderPaymentStatus}${
      effectiveRef ? ` (Ref: ${effectiveRef})` : ''
    }`,
  });

  return jsonResponse(
    {
      ok: true,
      transaction: updatedTx,
      orderPaymentStatus,
    },
    200,
    cors
  );
});
