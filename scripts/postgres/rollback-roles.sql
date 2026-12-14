-- Undo scripts/postgres/roles.sql: everything back to postgres, the three roles
-- dropped, database CONNECT back to PUBLIC. Only after the backend and the
-- exporter are back on the postgres credentials (git revert of the workload
-- commits and a Flux reconcile), otherwise they lose their logins:
--   kubectl -n taskflow exec -i deploy/postgres-db -- psql -X -U postgres -d taskflow < scripts/postgres/rollback-roles.sql
\set ON_ERROR_STOP on
BEGIN;

SELECT 'REASSIGN OWNED BY taskflow_migrator TO postgres'
WHERE EXISTS (SELECT FROM pg_roles WHERE rolname = 'taskflow_migrator')
\gexec

-- Revokes every privilege, default privilege and membership of the roles here
-- and on shared objects (the database itself).
SELECT format('DROP OWNED BY %I', r), format('DROP ROLE %I', r)
FROM unnest(ARRAY['taskflow_app', 'postgres_exporter', 'taskflow_migrator']) AS r
WHERE EXISTS (SELECT FROM pg_roles WHERE rolname = r)
\gexec

GRANT CONNECT, TEMPORARY ON DATABASE taskflow TO PUBLIC;

COMMIT;
\echo rollback-roles.sql applied
