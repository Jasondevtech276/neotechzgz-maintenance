\set ON_ERROR_STOP on
WITH definitions AS (
  SELECT
    c.relname AS table_name,
    t.tgname AS trigger_name,
    pg_get_triggerdef(t.oid,true) AS trigger_definition,
    t.tgenabled::text AS trigger_enabled,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS function_args,
    pg_get_functiondef(p.oid) AS function_definition,
    p.prosecdef,
    coalesce(p.proconfig::text,'') AS function_config
  FROM pg_trigger t
  JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  JOIN pg_proc p ON p.oid=t.tgfoid
  WHERE n.nspname='auth'
    AND c.relname IN ('users','identities')
    AND NOT t.tgisinternal
)
SELECT md5(coalesce(string_agg(
  table_name||'|'||trigger_name||'|'||trigger_definition||'|'||trigger_enabled||'|'||
  function_name||'|'||function_args||'|'||function_definition||'|'||
  prosecdef::text||'|'||function_config,
  E'\n' ORDER BY table_name,trigger_name
),''))
FROM definitions;
