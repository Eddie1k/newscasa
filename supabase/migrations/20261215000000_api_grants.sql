-- =====================================================================
-- Newscasa: give the API roles access to the tables.
-- Newer Supabase projects don't grant this automatically. Row-level
-- security still decides which rows each role can see or change;
-- these grants only let the roles reach the tables at all.
-- =====================================================================

grant usage on schema public to anon, authenticated, service_role;

-- Jobs (secret key): full access, RLS bypassed
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- Signed-in users: RLS policies limit what they can actually do
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- Signed-out readers: read only, and RLS limits it to published content
grant select on all tables in schema public to anon;

-- Functions used inside access rules
grant execute on function public.has_role_at_least(public.user_role) to anon, authenticated, service_role;
grant execute on function public.is_system_change() to anon, authenticated, service_role;

-- Only the jobs refresh the monthly summaries
grant execute on function public.refresh_coverage_monthly(date, text) to service_role;

-- Same rules for tables and sequences added by future migrations
alter default privileges in schema public grant select, insert, update, delete on tables to service_role, authenticated;
alter default privileges in schema public grant select on tables to anon;
alter default privileges in schema public grant usage, select on sequences to service_role, authenticated;