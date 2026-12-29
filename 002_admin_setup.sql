-- =============================================================================
-- Alder & Moss — One-Time Store Owner Admin Promotion (002)
-- Run this ONLY in Supabase Dashboard -> SQL Editor (never from the browser)
-- AFTER you have registered your own account on the website.
--
-- Replace YOUR_OWNER_EMAIL@EXAMPLE.COM with the email you registered.
-- Contains NO passwords and NO API keys.
-- =============================================================================

update public.profiles
set role = 'admin'
where lower(email) = lower('YOUR_OWNER_EMAIL@EXAMPLE.COM');

-- Verify the promotion succeeded (should return 1 row with role = 'admin'):
select id, name, email, role, created_at
from public.profiles
where role = 'admin';
