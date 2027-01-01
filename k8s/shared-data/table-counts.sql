-- Exact row count of every table, every sequence position, and every function
-- that does not belong to an extension. Run it with
-- `psql -At` on two databases and diff the output (RUNBOOK.md step 3).
select format('%I.%I', schemaname, tablename) || ' ' ||
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text
from pg_tables where schemaname not in ('pg_catalog', 'information_schema') order by 1;
select 'sequence ' || schemaname || '.' || sequencename || ' ' || coalesce(last_value::text, 'unused') from pg_sequences order by 1;
select 'function ' || p.oid::regprocedure from pg_proc p
where p.pronamespace not in ('pg_catalog'::regnamespace, 'information_schema'::regnamespace)
  and not exists (select from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
order by 1;
