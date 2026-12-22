select jsonb_build_object(
 'columns', (select jsonb_object_agg(table_name, h) from (select table_name, md5(string_agg(column_name||':'||data_type||':'||is_nullable||':'||coalesce(column_default,''), ',' order by column_name)) h from information_schema.columns where table_schema='public' and table_name ~ '^pi_' group by 1) x),
 'constraints', (select jsonb_object_agg(k, h) from (select c.relname||'.'||o.conname k, md5(pg_get_constraintdef(o.oid)) h from pg_constraint o join pg_class c on c.oid=o.conrelid join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relname ~ '^pi_') x),
 'triggers', (select jsonb_object_agg(k, h) from (select c.relname||'.'||t.tgname k, md5(pg_get_triggerdef(t.oid)) h from pg_trigger t join pg_class c on c.oid=t.tgrelid join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relname ~ '^pi_' and not t.tgisinternal) x),
 'policies', (select jsonb_object_agg(tablename||'.'||policyname, md5(concat_ws('|', cmd, roles::text, qual, with_check))) from pg_policies where schemaname='public' and tablename ~ '^pi_'),
 'functions', (select jsonb_object_agg(k, h) from (select p.proname||'('||oidvectortypes(p.proargtypes)||')' k, md5(regexp_replace(p.prosrc, '\s+', ' ', 'g')) h from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname ~ '^pi_') x)
) as j
