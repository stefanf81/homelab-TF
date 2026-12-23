-- TaskFlow PostgreSQL least privilege (SEC-03). Idempotent: safe to re-run, e.g.
-- after a restore or to rotate the three passwords.
--
--   postgres            superuser: administration, extensions, backups (kubectl exec only)
--   taskflow_migrator   Flyway: owns every application table/sequence/view and
--                       flyway_schema_history; CREATE on the schema and database
--                       (the latter only for trusted extensions such as btree_gist)
--   taskflow_app        the backend at runtime: DML on application tables, sequences;
--                       no DDL, no access to flyway_schema_history
--   postgres_exporter   pg_monitor only: statistics, no application data
--
-- Never run by hand: scripts/postgres/apply-roles.sh feeds the passwords from the
-- SOPS Secret taskflow-db-roles (gitops/apps/taskflow/taskflow-db-roles-secrets.yaml)
-- as psql variables over stdin, so they appear in no argv and no file.
-- Required psql variables: migrator_password, app_password, exporter_password.
-- Changing nothing for the running workloads: `postgres` keeps every right, so the
-- old deployment keeps working until it is switched to the new roles.
\set ON_ERROR_STOP on
\set QUIET on

\if :{?bootstrap_roles}
\else
  \set bootstrap_roles false
\endif

BEGIN;

-- Refuse the wrong phase before changing logins or privileges.
\if :bootstrap_roles
  DO $$
  BEGIN
    IF to_regclass('public.flyway_schema_history') IS NOT NULL THEN
      RAISE EXCEPTION 'Flyway history already exists; run apply-roles.sh without --bootstrap after migrations finish';
    END IF;
  END
  $$;
\else
  DO $$
  BEGIN
    IF to_regclass('public.flyway_schema_history') IS NULL THEN
      RAISE EXCEPTION 'Flyway history is missing; run apply-roles.sh --bootstrap, then let Flyway migrate the database';
    END IF;
  END
  $$;
\endif

SELECT format('CREATE ROLE %I', r)
FROM unnest(ARRAY['taskflow_migrator', 'taskflow_app', 'postgres_exporter']) AS r
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r)
\gexec

-- Connection limits: Flyway uses 1-2 connections at start-up; the app's fixed pool
-- (25 today) doubles during a RollingUpdate surge; the exporter holds one or two.
ALTER ROLE taskflow_migrator LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
  CONNECTION LIMIT 5 PASSWORD :'migrator_password';
ALTER ROLE taskflow_app NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
  CONNECTION LIMIT 60 PASSWORD :'app_password';
ALTER ROLE postgres_exporter LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
  CONNECTION LIMIT 5 PASSWORD :'exporter_password';

GRANT pg_monitor TO postgres_exporter;

-- Database: only the three roles (and superusers) may connect.
REVOKE ALL ON DATABASE taskflow FROM PUBLIC;
GRANT CONNECT ON DATABASE taskflow TO taskflow_migrator, taskflow_app, postgres_exporter;
GRANT CREATE ON DATABASE taskflow TO taskflow_migrator;

-- Schema: only the migrator creates objects (PUBLIC has no CREATE since PG 15;
-- repeated here so a restored older dump cannot bring it back).
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO taskflow_migrator;
GRANT USAGE ON SCHEMA public TO taskflow_app, postgres_exporter;

\if :bootstrap_roles
  -- Flyway connects as the migrator. Keep the runtime account disabled until
  -- application tables exist and the history table is excluded from its grants.
  ALTER ROLE taskflow_app NOLOGIN;
\else

-- Ownership of every application object in public moves to the migrator. Extension
-- members (pg_stat_statements views, btree_gist/pg_trgm functions) stay with
-- postgres. Sequences owned by a column follow their table; indexes and row types
-- follow automatically.
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.oid::regclass AS obj, c.relkind
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
      AND c.relowner <> 'taskflow_migrator'::regrole
      AND NOT EXISTS (SELECT FROM pg_depend d
                      WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
      AND NOT (c.relkind = 'S' AND EXISTS (SELECT FROM pg_depend d
                      WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype IN ('a', 'i')))
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO taskflow_migrator',
      CASE r.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW'
                     WHEN 'S' THEN 'SEQUENCE' WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END,
      r.obj);
  END LOOP;

  FOR r IN
    SELECT t.oid::regtype AS obj
    FROM pg_type t
    JOIN pg_namespace n ON n.oid = t.typnamespace
    WHERE n.nspname = 'public' AND t.typtype IN ('e', 'd', 'r', 'm')
      AND t.typowner <> 'taskflow_migrator'::regrole
      AND NOT EXISTS (SELECT FROM pg_depend d
                      WHERE d.classid = 'pg_type'::regclass AND d.objid = t.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER TYPE %s OWNER TO taskflow_migrator', r.obj);
  END LOOP;

  FOR r IN
    SELECT p.oid::regprocedure AS obj, p.prokind
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.prokind IN ('f', 'p')
      AND p.proowner <> 'taskflow_migrator'::regrole
      AND NOT EXISTS (SELECT FROM pg_depend d
                      WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO taskflow_migrator',
      CASE r.prokind WHEN 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END, r.obj);
  END LOOP;

  -- Runtime DML on every application table and view, except Flyway's history.
  FOR r IN
    SELECT c.oid::regclass AS obj
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
      AND c.relowner = 'taskflow_migrator'::regrole
      AND c.relname <> 'flyway_schema_history'
  LOOP
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO taskflow_app', r.obj);
  END LOOP;

  FOR r IN
    SELECT c.oid::regclass AS obj
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind = 'S' AND c.relowner = 'taskflow_migrator'::regrole
  LOOP
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO taskflow_app', r.obj);
  END LOOP;
END
$$;

REVOKE ALL ON TABLE public.flyway_schema_history FROM taskflow_app;

-- Install defaults only after Flyway creates its history, so they apply to
-- future application objects without granting access to the history table.
ALTER DEFAULT PRIVILEGES FOR ROLE taskflow_migrator IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO taskflow_app;
ALTER DEFAULT PRIVILEGES FOR ROLE taskflow_migrator IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO taskflow_app;

ALTER ROLE taskflow_app LOGIN;
\endif

COMMIT;

\set QUIET off
\if :bootstrap_roles
  \echo Bootstrap roles applied. After Flyway finishes migrating, run apply-roles.sh without --bootstrap.
\else
  \echo roles.sql applied
\endif
