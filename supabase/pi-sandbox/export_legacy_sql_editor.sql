-- READ-ONLY export of the four legacy rows. Run in the PRODUCTION Supabase SQL Editor (Dashboard > SQL Editor > New query).
-- It is a single SELECT: it changes nothing, needs no password, key or token, and touches no other table or setting.
-- Returns ONE cell named "export": a JSON array of {id, data, updated_at} with the complete payloads.
select jsonb_agg(jsonb_build_object('id', id, 'data', data, 'updated_at', updated_at) order by id) as export
from workspace
where id in ('tgk_llv_v1', 'tgk_skus_v1', 'tgk_mapper_v2', 'tgk_mm_v1');
