WITH definitions AS (
    SELECT 'column'::text AS kind,
        format('%I|%s|%I|%s|%s|%s',table_name,ordinal_position,column_name,udt_name,is_nullable,coalesce(column_default,''))
        AS detail
    FROM information_schema.columns
    WHERE table_schema='auth' AND table_name IN ('users','identities')
    UNION ALL
    SELECT 'constraint', format('%s|%s|%s',c.relname,con.conname,pg_get_constraintdef(con.oid,true))
    FROM pg_constraint con
    JOIN pg_class c ON c.oid=con.conrelid
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='auth' AND c.relname IN ('users','identities')
    UNION ALL
    SELECT 'index', format('%s|%s',tablename,indexdef)
    FROM pg_indexes
    WHERE schemaname='auth' AND tablename IN ('users','identities')
)
SELECT md5(coalesce(string_agg(kind || ':' || detail,E'\n' ORDER BY kind,detail),''))
FROM definitions;
