-- PARTIAL rollback of 20261222005000. NOT a complete restoration. Run in ONE transaction (psql -1). NOT approved to run.
-- Restores, from the snapshot the migration took of this database: earlier functions (with their search paths), function
-- permissions, triggers, row security policies, check constraints and TRUNCATE grants.
-- STAYS BEHIND, on purpose, so that no record is lost: the new tables and their rows and guards, the two views, the new
-- functions, the new columns (with the foreign key on fit_releases.evidence_id). Evidence named by the new tables stays undeletable.
-- It reopens the gaps the reviews found: keep research jobs stopped afterwards.

LOCK TABLE pi_jobs, pi_job_steps IN EXCLUSIVE MODE;
do $$ begin
  if to_regclass('public.pi_migration_005000_prestate') is null or not exists (select 1 from pi_migration_005000_prestate) then
    raise exception 'PI_ROLLBACK: no snapshot, so nothing can be restored safely'; end if;
  if exists (select 1 from pi_jobs where status in ('queued', 'running')) then raise exception 'PI_ROLLBACK: research jobs are queued or running'; end if;
end $$;
set local check_function_bodies = off;

do $$ declare r record; g record; cur text; begin
  for r in select obj, ddl from pi_migration_005000_prestate where kind = 'function' order by id loop
    execute r.ddl;
    execute format('revoke all on function %s from public, anon, authenticated, service_role', r.obj);
    for g in select ddl from pi_migration_005000_prestate where kind = 'function_grant' and obj = r.obj loop
      execute format('grant execute on function %s to %s', r.obj, g.ddl);
    end loop;
  end loop;

  for r in select c.relname, t.tgname from pg_trigger t join pg_class c on c.oid = t.tgrelid
            where c.relnamespace = 'public'::regnamespace and not t.tgisinternal
              and c.relname in (select obj from pi_migration_005000_prestate where kind = 'table')
              and c.relname || '.' || t.tgname not in (select obj from pi_migration_005000_prestate where kind = 'trigger') loop
    execute format('drop trigger %I on %I', r.tgname, r.relname);
  end loop;
  for r in select split_part(obj, '.', 1) tbl, split_part(obj, '.', 2) name, ddl from pi_migration_005000_prestate where kind = 'trigger' loop
    select pg_get_triggerdef(t.oid) into cur from pg_trigger t join pg_class c on c.oid = t.tgrelid where c.relname = r.tbl and t.tgname = r.name;
    if cur is distinct from r.ddl then
      execute format('drop trigger if exists %I on %I', r.name, r.tbl);
      execute r.ddl;
    end if;
  end loop;

  for r in select split_part(obj, '.', 1) tbl, split_part(obj, '.', 2) name, ddl from pi_migration_005000_prestate where kind = 'policy' loop
    execute format('drop policy if exists %I on %I', r.name, r.tbl);
    execute r.ddl;
  end loop;

  for r in select c.relname tbl, o.conname name from pg_constraint o join pg_class c on c.oid = o.conrelid
            where c.relnamespace = 'public'::regnamespace and o.contype = 'c'
              and c.relname in (select obj from pi_migration_005000_prestate where kind = 'table')
              and not exists (select 1 from pi_migration_005000_prestate s where s.kind = 'check' and s.obj = c.relname || '.' || o.conname and s.ddl = pg_get_constraintdef(o.oid)) loop
    execute format('alter table %I drop constraint %I', r.tbl, r.name);
  end loop;
  for r in select split_part(obj, '.', 1) tbl, split_part(obj, '.', 2) name, ddl from pi_migration_005000_prestate s where kind = 'check'
              and not exists (select 1 from pg_constraint o join pg_class c on c.oid = o.conrelid where c.relname || '.' || o.conname = s.obj) loop
    execute format('alter table %I add constraint %I %s', r.tbl, r.name, r.ddl);
  end loop;

  for r in select obj, ddl from pi_migration_005000_prestate where kind = 'truncate_grant' loop
    execute format('grant truncate on %I to %s', r.obj, r.ddl);
  end loop;
end $$;

delete from pi_migration_005000_prestate;   -- so a later re-application takes a fresh snapshot
