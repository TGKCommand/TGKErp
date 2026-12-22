import { test } from 'node:test';
import assert from 'node:assert/strict';
import { db, sql, asUser } from './helpers.ts';

test('pi_tick_valid: matches only the Vault secret; short, missing and wrong values refused; only the service role may call it', async () => {
  await sql(`delete from vault.secrets where name = 'pi_tick_secret'`);
  assert.equal((await db.rpc('pi_tick_valid', { secret: 'x'.repeat(40) })).data, false);                       // no secret stored
  const good = 'g'.repeat(48);
  await sql(`insert into vault.secrets (name, secret) values ('pi_tick_secret', '${good}')`);
  assert.equal((await db.rpc('pi_tick_valid', { secret: good })).data, true);
  assert.equal((await db.rpc('pi_tick_valid', { secret: good + 'x' })).data, false);
  assert.equal((await db.rpc('pi_tick_valid', {})).data, false);
  await sql(`delete from vault.secrets where name = 'pi_tick_secret'; insert into vault.secrets (name, secret) values ('pi_tick_secret', 'short')`);
  assert.equal((await db.rpc('pi_tick_valid', { secret: 'short' })).data, false);                              // too short to trust
  await sql(`delete from vault.secrets where name = 'pi_tick_secret'`);
  await assert.rejects(asUser('00000000-0000-0000-0000-000000000001', `select pi_tick_valid('{}'::jsonb)`), /permission|42501/);
});

test('every pi_* function the engine may reach is executable by service_role (Supabase gives PUBLIC no implicit execute)', async () => {
  const missing = await sql(`select coalesce(string_agg(p.proname, ','), '') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'pi\\_%' and p.prokind = 'f' and not has_function_privilege('service_role', p.oid, 'execute')
      and p.proname not in ('pi_guard_approval', 'pi_release_fit_lock', 'pi_resolve_competitor_dispute', 'pi_review_competitor_hold', 'pi_register_protected', 'pi_release_evidence', 'pi_require_reviewer', 'pi_decide_change', 'pi_load_shop_snapshot', 'pi_set_shop_match' /* approvals and internals: the engine must NOT run these; 95_protection_tests.sql and 96_history_tests.sql assert each refusal */) and p.prorettype <> 'trigger'::regtype`);
  assert.equal(missing, '');
});
