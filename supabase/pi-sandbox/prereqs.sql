-- SANDBOX ONLY. The Parts Intelligence migrations read an existing `profiles` table (id, email, full_name, role) that production already has.
-- A fresh sandbox project does not, so create a minimal one first. Never run this on production.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text, full_name text, role text, created_at timestamptz default now()
);
grant select on public.profiles to authenticated;
-- After signing up two test users in the sandbox (Authentication > Users), make one an administrator and one ordinary staff:
--   insert into public.profiles (id, email, role) values ('<admin-user-uuid>', 'admin@example.test', 'admin'), ('<staff-user-uuid>', 'staff@example.test', 'warehouse');
