# Parts Intelligence Center - database tests

Runs `supabase/migrations/20261221000000_pi_stage1_schema.sql` against a THROWAWAY Postgres and checks:
constraints, duplicate detection, evidence requirements (including at COMMIT), RLS (anon / non-staff / staff / admin),
job ownership and isolation, conflict and freshness views, and that the migration only touches `pi_*` objects.

    PGHOST=/tmp PGPORT=54329 PGUSER=pgtest supabase/tests/pi/run_tests.sh

The script creates and drops a database named `pi_test`. Never point it at the live project.
`00_supabase_stub.sql` fakes the Supabase pieces (auth.uid(), roles, auth.users, profiles) for the test database only.
