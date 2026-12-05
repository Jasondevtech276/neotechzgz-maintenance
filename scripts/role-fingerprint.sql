\set ON_ERROR_STOP on
WITH definitions AS (
  SELECT
    'role'::text AS kind,
    rolname AS object_name,
    md5(concat_ws('|',rolsuper,rolinherit,rolcreaterole,rolcreatedb,
      rolcanlogin,rolreplication,rolbypassrls,rolconnlimit,
      coalesce(rolvaliduntil::text,''))) AS fingerprint
  FROM pg_roles
  WHERE rolname='vercel_app'

  UNION ALL
  SELECT
    'membership',
    granted.rolname||'>'||member.rolname,
    md5(concat_ws('|',m.admin_option))
  FROM pg_auth_members m
  JOIN pg_roles granted ON granted.oid=m.roleid
  JOIN pg_roles member ON member.oid=m.member
  WHERE granted.rolname='vercel_app' OR member.rolname='vercel_app'
)
SELECT kind||'|'||object_name||'|'||fingerprint
FROM definitions
ORDER BY kind,object_name;

SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname='vercel_app')
  THEN 'vercel_app|present'
  ELSE 'vercel_app|MISSING'
END;
