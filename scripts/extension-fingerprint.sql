\set ON_ERROR_STOP on
SELECT extname||'|'||extversion||'|'||n.nspname
FROM pg_extension e
JOIN pg_namespace n ON n.oid=e.extnamespace
ORDER BY extname;
