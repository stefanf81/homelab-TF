-- Read-only check of the SEC-03 role layout (scripts/postgres/roles.sql). Raises an
-- error, and psql exits non-zero, on the first violation; prints one summary line
-- otherwise. Run as postgres in the taskflow database:
--   kubectl -n taskflow exec -i deploy/postgres-db -- psql -X -U postgres -d taskflow < scripts/postgres/verify-roles.sql
\set ON_ERROR_STOP on
BEGIN READ ONLY;

DO $$
DECLARE
  bad text;
  app_tables int;
BEGIN
  SELECT string_agg(r, ', ') INTO bad
  FROM unnest(ARRAY['taskflow_migrator', 'taskflow_app', 'postgres_exporter']) AS r
  WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r AND rolcanlogin
                    AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls));
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'missing or over-privileged role(s): %', bad; END IF;

  -- Ownership: nothing in public belongs to postgres except extension members.
  SELECT string_agg(c.relname, ', ') INTO bad
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
    AND c.relowner <> 'taskflow_migrator'::regrole
    AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e');
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'not owned by taskflow_migrator: %', bad; END IF;

  -- Runtime role: full DML on every application table, nothing on Flyway's history.
  SELECT count(*), string_agg(c.relname, ', ') FILTER (WHERE NOT (
           has_table_privilege('taskflow_app', c.oid, 'SELECT') AND has_table_privilege('taskflow_app', c.oid, 'INSERT')
       AND has_table_privilege('taskflow_app', c.oid, 'UPDATE') AND has_table_privilege('taskflow_app', c.oid, 'DELETE')))
    INTO app_tables, bad
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm') AND c.relname <> 'flyway_schema_history'
    AND NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e');
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'taskflow_app lacks DML on: %', bad; END IF;

  IF has_table_privilege('taskflow_app', 'public.flyway_schema_history', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE') THEN
    RAISE EXCEPTION 'taskflow_app can access flyway_schema_history';
  END IF;

  SELECT string_agg(c.relname, ', ') INTO bad
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  -- CASE: the planner may evaluate the function before the relkind filter, and
  -- has_sequence_privilege() raises on anything that is not a sequence.
  WHERE n.nspname = 'public'
    AND CASE WHEN c.relkind = 'S' THEN NOT has_sequence_privilege('taskflow_app', c.oid, 'USAGE') ELSE false END;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'taskflow_app lacks USAGE on sequence(s): %', bad; END IF;

  SELECT string_agg(c.relname, ', ') INTO bad
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p')
    AND has_table_privilege('taskflow_app', c.oid, 'TRUNCATE,REFERENCES,TRIGGER');
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'taskflow_app has DDL-like table rights on: %', bad; END IF;

  IF has_schema_privilege('taskflow_app', 'public', 'CREATE')
     OR has_database_privilege('taskflow_app', 'taskflow', 'CREATE') THEN
    RAISE EXCEPTION 'taskflow_app can create objects';
  END IF;

  -- Exporter: statistics, no application data.
  IF NOT pg_has_role('postgres_exporter', 'pg_monitor', 'MEMBER') THEN
    RAISE EXCEPTION 'postgres_exporter is not a member of pg_monitor';
  END IF;
  SELECT string_agg(c.relname, ', ') INTO bad
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p')
    AND has_table_privilege('postgres_exporter', c.oid, 'SELECT');
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'postgres_exporter can read application data: %', bad; END IF;

  -- Migrator can create (schema) and future objects inherit the runtime grants.
  IF NOT has_schema_privilege('taskflow_migrator', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'taskflow_migrator cannot create in public';
  END IF;
  IF (SELECT count(DISTINCT (a.defaclobjtype, p.privilege_type))
      FROM pg_default_acl a CROSS JOIN LATERAL aclexplode(a.defaclacl) p
      WHERE a.defaclrole = 'taskflow_migrator'::regrole AND a.defaclnamespace = 'public'::regnamespace
        AND p.grantee = 'taskflow_app'::regrole
        AND ((a.defaclobjtype = 'r' AND p.privilege_type IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE'))
          OR (a.defaclobjtype = 'S' AND p.privilege_type IN ('USAGE', 'SELECT')))) <> 6 THEN
    RAISE EXCEPTION 'default privileges for taskflow_migrator are incomplete';
  END IF;

  IF has_database_privilege('public', 'taskflow', 'CONNECT') THEN
    RAISE EXCEPTION 'PUBLIC can still connect to taskflow';
  END IF;

  RAISE NOTICE 'OK: 3 roles, % application tables owned by taskflow_migrator with runtime DML for taskflow_app, exporter on pg_monitor', app_tables;
END
$$;

COMMIT;
