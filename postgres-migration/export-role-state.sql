\set QUIET on
\pset tuples_only on
\pset format unaligned

COPY (
  SELECT json_build_object(
    'source_container', :'source_container',
    'role', json_build_object(
      'name', role.rolname,
      'password_verifier', role.rolpassword,
      'is_superuser', role.rolsuper,
      'inherit', role.rolinherit,
      'can_create_role', role.rolcreaterole,
      'can_create_db', role.rolcreatedb,
      'can_login', role.rolcanlogin,
      'replication', role.rolreplication,
      'bypass_row_level_security', role.rolbypassrls,
      'connection_limit', role.rolconnlimit,
      'valid_until', role.rolvaliduntil
    ),
    'memberships', COALESCE((
      SELECT json_agg(json_build_object(
        'role', parent.rolname,
        'admin_option', membership.admin_option,
        'inherit_option', membership.inherit_option,
        'set_option', membership.set_option
      ) ORDER BY parent.rolname)
      FROM pg_auth_members AS membership
      JOIN pg_roles AS parent ON parent.oid = membership.roleid
      WHERE membership.member = role.oid
    ), '[]'::json),
    'settings', COALESCE((
      SELECT json_agg(json_build_object(
        'database', database.datname,
        'configuration', setting.setconfig
      ) ORDER BY database.datname)
      FROM pg_db_role_setting AS setting
      JOIN pg_database AS database ON database.oid = setting.setdatabase
      WHERE setting.setrole = role.oid
    ), '[]'::json)
  )::text
  FROM pg_authid AS role
  WHERE role.rolname NOT LIKE 'pg\_%'
    AND role.rolname <> 'postgres'
  ORDER BY role.rolname
) TO STDOUT;
