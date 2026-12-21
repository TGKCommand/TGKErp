-- Parts Intelligence: staff access now requires a profile with a role.
-- Before: pi_is_staff() was true for ANY profile row. A newly registered user gets a profile with a NULL role (trigger on auth.users),
-- so such a user could read Parts Intelligence data. After: the profile must exist AND its role must be non-null and non-blank.
-- admin / super_user are still administrators (pi_is_admin is unchanged and implies staff). Staff stay read-only: no policy is touched here.
-- Replaces one function only (create or replace keeps its existing grants). Does not touch profiles, its policies, or any non-pi object. Idempotent.
create or replace function pi_is_staff() returns boolean
  language sql stable security definer set search_path = public as
$$ select auth.uid() is not null
      and exists (select 1 from profiles p
                  where p.id = auth.uid() and p.role is not null and btrim(p.role) <> '') $$;
