-- Parts Intelligence: measurement history for the rod specs carried over from the old Lowering Link Dashboard.
-- The imported record in pi_legacy_records is never changed. Every request to measure and every measurement is a new row; nothing is
-- edited or deleted, so a correction is simply a newer row. A measurement is NOT a verification: it changes no status, evidence or confidence.
-- Staff read, admins add. Creates one table and its functions. Idempotent.
create table if not exists pi_rod_measurements (
  id uuid primary key default gen_random_uuid(),
  record_id uuid not null references pi_legacy_records(id) on delete restrict,
  field text not null check (field in ('length_front_mm', 'length_rear_mm', 'thread', 'rod_diameter_mm')),
  event text not null check (event in ('awaiting', 'measured')),
  value_num numeric check (value_num > 0 and value_num < 2000),
  value_text text check (char_length(value_text) between 1 and 60),
  measured_by text check (char_length(measured_by) between 1 and 80),
  measured_on date,
  method text check (char_length(method) <= 200),
  note text check (char_length(note) <= 500),
  entered_by uuid not null default auth.uid(),
  created_at timestamptz not null default now(),
  seq bigint generated always as identity,
  constraint pi_rod_measured_complete check (event <> 'measured' or (measured_by is not null and btrim(measured_by) <> '' and measured_on is not null
    and case when field = 'thread' then value_text is not null and btrim(value_text) <> '' and value_num is null else value_num is not null and value_text is null end)),
  constraint pi_rod_request_has_no_value check (event = 'measured' or (value_num is null and value_text is null and measured_by is null and measured_on is null))
);
create index if not exists pi_rod_measurements_record on pi_rod_measurements (record_id, field, seq);

create or replace function pi_rod_measurement_guard() returns trigger language plpgsql as $$
begin
  if tg_op <> 'INSERT' then raise exception 'measurement history is append-only; add a new entry instead' using errcode = '42501'; end if;
  if auth.uid() is not null then new.entered_by := auth.uid(); end if;          -- who typed it in and when are never taken from the caller
  new.created_at := now();
  if new.measured_on > current_date + 1 then raise exception 'the measurement date is in the future' using errcode = '22007'; end if;
  if not exists (select 1 from pi_legacy_records r where r.id = new.record_id and r.tool = 'lowering_link') then
    raise exception 'measurements attach to a lowering-link record only' using errcode = '23514'; end if;
  return new;
end $$;
drop trigger if exists pi_rod_measurement_guard on pi_rod_measurements;
create trigger pi_rod_measurement_guard before insert or update or delete on pi_rod_measurements for each row execute function pi_rod_measurement_guard();

alter table pi_rod_measurements enable row level security;
revoke all on pi_rod_measurements from anon, public, authenticated, service_role;
grant select, insert on pi_rod_measurements to authenticated;
grant select on pi_rod_measurements to service_role;
drop policy if exists pi_rod_measurements_read on pi_rod_measurements;
create policy pi_rod_measurements_read on pi_rod_measurements for select to authenticated using (pi_is_staff());
drop policy if exists pi_rod_measurements_add on pi_rod_measurements;
create policy pi_rod_measurements_add on pi_rod_measurements for insert to authenticated with check (pi_is_admin());
revoke all on function pi_rod_measurement_guard() from anon, public;
