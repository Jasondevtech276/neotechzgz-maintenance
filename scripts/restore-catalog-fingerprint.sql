\set ON_ERROR_STOP on
WITH app_schemas AS (
  SELECT n.oid, n.nspname, n.nspowner, n.nspacl
  FROM pg_namespace n
  WHERE n.nspname NOT IN (
    'pg_catalog','information_schema','_realtime','auth','storage','vault','realtime',
    'extensions','graphql','graphql_public','pgbouncer','pgsodium',
    'pgsodium_masks','pgmq','cron','net','supabase_functions','supabase_vault'
  )
    AND n.nspname !~ '^pg_'
),
fingerprints AS (
  SELECT
    'schema'::text AS kind,
    s.nspname AS object_name,
    md5(concat_ws('|',pg_get_userbyid(s.nspowner),coalesce(s.nspacl::text,''))) AS fingerprint
  FROM app_schemas s

  UNION ALL
  SELECT
    'relation',
    s.nspname||'.'||c.relname,
    md5(concat_ws('|',
      c.relkind,c.relpersistence,c.relrowsecurity,c.relforcerowsecurity,
      coalesce(c.reloptions::text,''),pg_get_userbyid(c.relowner),
      coalesce(c.relacl::text,''),
      CASE WHEN c.relkind IN ('v','m') THEN pg_get_viewdef(c.oid,true) ELSE '' END
    ))
  FROM pg_class c
  JOIN app_schemas s ON s.oid=c.relnamespace
  WHERE c.relkind IN ('r','p','v','m','S','f')

  UNION ALL
  SELECT
    'column',
    s.nspname||'.'||c.relname||'.'||a.attnum::text||'.'||a.attname,
    md5(concat_ws('|',
      a.attnum,a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,
      coalesce(pg_get_expr(ad.adbin,ad.adrelid),''),
      a.attidentity,a.attgenerated,coalesce(coll.collname,''),
      a.attstorage,a.attcompression
    ))
  FROM pg_attribute a
  JOIN pg_class c ON c.oid=a.attrelid
  JOIN app_schemas s ON s.oid=c.relnamespace
  LEFT JOIN pg_attrdef ad ON ad.adrelid=a.attrelid AND ad.adnum=a.attnum
  LEFT JOIN pg_collation coll ON coll.oid=a.attcollation
  WHERE a.attnum>0 AND NOT a.attisdropped

  UNION ALL
  SELECT
    'constraint',
    s.nspname||'.'||c.relname||'.'||con.conname,
    md5(concat_ws('|',
      con.contype,con.condeferrable,con.condeferred,con.convalidated,
      pg_get_constraintdef(con.oid,true)
    ))
  FROM pg_constraint con
  JOIN pg_class c ON c.oid=con.conrelid
  JOIN app_schemas s ON s.oid=c.relnamespace

  UNION ALL
  SELECT
    'index',
    schemaname||'.'||tablename||'.'||indexname,
    md5(indexdef)
  FROM pg_indexes
  WHERE schemaname IN (SELECT nspname FROM app_schemas)

  UNION ALL
  SELECT
    'routine',
    s.nspname||'.'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')',
    md5(concat_ws('|',
      pg_get_functiondef(p.oid),pg_get_userbyid(p.proowner),
      coalesce(p.proacl::text,''),p.prosecdef,p.provolatile,
      p.proparallel,coalesce(p.proconfig::text,'')
    ))
  FROM pg_proc p
  JOIN app_schemas s ON s.oid=p.pronamespace
  WHERE p.prokind IN ('f','p','w')

  UNION ALL
  SELECT
    'trigger',
    s.nspname||'.'||c.relname||'.'||t.tgname,
    md5(concat_ws('|',pg_get_triggerdef(t.oid,true),t.tgenabled))
  FROM pg_trigger t
  JOIN pg_class c ON c.oid=t.tgrelid
  JOIN app_schemas s ON s.oid=c.relnamespace
  WHERE NOT t.tgisinternal

  UNION ALL
  SELECT
    'policy',
    schemaname||'.'||tablename||'.'||policyname,
    md5(concat_ws('|',permissive,roles::text,cmd,coalesce(qual,''),coalesce(with_check,'')))
  FROM pg_policies
  WHERE schemaname IN (SELECT nspname FROM app_schemas)

  UNION ALL
  SELECT
    'sequence',
    s.nspname||'.'||c.relname,
    md5(concat_ws('|',q.seqstart,q.seqincrement,q.seqmax,q.seqmin,q.seqcache,q.seqcycle))
  FROM pg_sequence q
  JOIN pg_class c ON c.oid=q.seqrelid
  JOIN app_schemas s ON s.oid=c.relnamespace

  UNION ALL
  SELECT
    'type',
    s.nspname||'.'||t.typname,
    md5(concat_ws('|',t.typtype,t.typcategory,t.typnotnull,
      coalesce(t.typdefault,''),t.typtypmod,t.typbasetype,t.typcollation))
  FROM pg_type t
  JOIN app_schemas s ON s.oid=t.typnamespace
  WHERE t.typtype IN ('d','e','r')
     OR (t.typtype='c' AND t.typrelid=0)

  UNION ALL
  SELECT
    'enum',
    s.nspname||'.'||t.typname||'.'||e.enumlabel,
    md5(concat_ws('|',e.enumlabel,e.enumsortorder))
  FROM pg_enum e
  JOIN pg_type t ON t.oid=e.enumtypid
  JOIN app_schemas s ON s.oid=t.typnamespace

  UNION ALL
  SELECT
    'default_acl',
    s.nspname||'.'||d.defaclobjtype::text||'.'||pg_get_userbyid(d.defaclrole),
    md5(coalesce(d.defaclacl::text,''))
  FROM pg_default_acl d
  JOIN app_schemas s ON s.oid=d.defaclnamespace
)
SELECT kind||'|'||object_name||'|'||fingerprint
FROM fingerprints
ORDER BY kind,object_name;
