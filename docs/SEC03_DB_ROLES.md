# PostgreSQL least privilege (SEC-03)

The backend and `postgres-exporter` used to log in as the `postgres` superuser. They
now use three ordinary roles; `postgres` is kept for administration through
`kubectl exec` only.

| Role | Used by | Rights |
|---|---|---|
| `taskflow_migrator` | Flyway, inside the backend at start-up (`SPRING_FLYWAY_*`) | Owns every application table, sequence and `flyway_schema_history`; `CREATE` on schema `public` and on the database (trusted extensions only); 5 connections |
| `taskflow_app` | The backend's HikariCP pool (`SPRING_DATASOURCE_*`) | `SELECT/INSERT/UPDATE/DELETE` on application tables, `USAGE/SELECT` on sequences; no DDL, no `TRUNCATE`, nothing on `flyway_schema_history`; 60 connections |
| `postgres_exporter` | `postgres-exporter` | `pg_monitor`; no application data; 5 connections |
| `postgres` | Humans, `pg_dump`, extensions | Superuser (unchanged) |

Files:

- `scripts/postgres/roles.sql`: idempotent; creates the roles, moves ownership,
  grants, default privileges for objects future migrations create, and revokes
  `CONNECT` on `taskflow` from `PUBLIC`.
- `scripts/postgres/verify-roles.sql`: read-only; fails on any deviation.
- `scripts/postgres/rollback-roles.sql`: everything back to `postgres`, roles dropped.
- `scripts/postgres/apply-roles.sh`: feeds the passwords from
  `gitops/apps/taskflow/taskflow-db-roles-secrets.yaml` to `roles.sql` over stdin and
  runs the verification after Flyway has migrated. Use the same revision of the
  Secret file that Flux deploys so the database and workloads agree.

## Empty database

Follow the [Flux bootstrap checklist](../gitops/FLUX_BOOTSTRAP.md#4-apply-the-fluxinstance-and-reconcile-layers).
Once PostgreSQL is ready, run `scripts/postgres/apply-roles.sh --bootstrap` with
`SOPS_AGE_KEY_FILE` set. This creates the three roles, lets the migrator and
exporter connect, and keeps the runtime login disabled. Flyway runs inside the
backend using its separate migrator credentials. Until role setup is finalized,
the backend will not become ready.

After the backend logs show that Flyway finished migrating, run
`scripts/postgres/apply-roles.sh` without `--bootstrap`. It grants runtime access
to the application tables and sequences, excludes `flyway_schema_history`,
installs the default grants for future migrations, and enables the runtime login
in the same transaction. The script then verifies the resulting privileges.
The backend can start on its next retry.

If interrupted before Flyway creates the history table, rerun with `--bootstrap`.
Once the history table exists, let Flyway finish (or resolve any migration
failure), then use the command without `--bootstrap`.

## Converting an existing database

The database must have the roles **before** Flux deploys a workload that logs in
with them. `roles.sql` changes nothing for clients that still use `postgres` (a
superuser ignores ownership and grants), so step 2 is safe while the old pods run.

1. Back up: `kubectl -n taskflow exec deploy/postgres-db -- pg_dump -U postgres -d taskflow -Fc > taskflow-$(date +%F).dump`
   and copy it off the host.
2. Apply and verify (`SOPS_AGE_KEY_FILE` must point at the age key):
   `scripts/postgres/apply-roles.sh`. Expected last lines: `NOTICE: OK: 3 roles, 13 application tables …`.
3. Push the exporter commit; check `pg_up == 1` and `pg_exporter_last_scrape_error == 0`
   in VictoriaMetrics, and `pg_stat_statements_calls_total` still present.
4. Push the backend commit. The rollout surges a pod that runs Flyway as
   `taskflow_migrator` and opens its pool as `taskflow_app`. Check:

   ```sql
   SELECT usename, application_name, count(*) FROM pg_stat_activity
   WHERE backend_type = 'client backend' GROUP BY 1, 2;
   -- expect taskflow_app | taskflow-backend | <pool size>, postgres_exporter | | 1-2
   ```

   and no `permission denied` / `must be owner` in the backend or PostgreSQL logs.

## Rehearsal (2026-12-14)

Against a restored copy of production (`pg_dump` of 2026-12-14, PostgreSQL 19.0,
the deployed backend digest `a8fafc32…` and `postgres-exporter` v0.21.1):

- `roles.sql` twice (idempotent), verification passes; rollback restores the
  original ownership and `PUBLIC` connect; re-apply passes.
- Denied as intended: app `CREATE TABLE`, `ALTER TABLE`, `TRUNCATE`, reading
  `flyway_schema_history`; exporter reading `app_users`; migrator `CREATE ROLE` and
  untrusted `CREATE EXTENSION dblink`. Allowed: migrator trusted `CREATE EXTENSION
  citext`; app DML on a table the migrator creates afterwards (default privileges).
- Backend: Flyway validated 44 migrations as `taskflow_migrator`, Hibernate
  `ddl-auto=validate` passed, all 25 pool connections were `taskflow_app`. Admin
  password re-sync on boot, mobile login, refresh, logout (denylist insert),
  admin/customer listings and a booking (with the overlap constraint rejecting a
  double booking) all worked with no permission error.
- Exporter: `pg_up 1`, no scrape errors, 50 `pg_stat_statements` series as in production.

## Migrations from now on

- Flyway runs as `taskflow_migrator`, which is not a superuser. A migration that
  needs an untrusted extension (`pg_stat_statements`, `dblink`, …) or a
  role/`ALTER SYSTEM` change fails: run that statement once as `postgres` first.
  Trusted extensions (`btree_gist`, `pg_trgm`, `citext`, `pgcrypto`) still work.
- New tables and sequences get the runtime grants automatically. A migration that
  creates objects in another schema needs explicit grants to `taskflow_app`.
- The migrator credentials are still inside the backend pod. Moving Flyway into a
  separate pre-deploy Job needs the backend image to provide a migrate-only mode:
  several migrations are Java classes (V21, V23, V25–V28, V32, V35–V37, V41, V43,
  V46), so a plain Flyway CLI with the SQL files cannot run them.

## Password rotation

`sops gitops/apps/taskflow/taskflow-db-roles-secrets.yaml` (40 chars `[A-Za-z0-9]`),
`scripts/postgres/apply-roles.sh`, then push: Reloader restarts the backend and
the exporter on the Secret change. Between the script and the rollout the running
pods keep their open connections; new connections fail until the rollout, so
do both in one sitting.

## Network logins: `pg_hba.conf` (2026-12-18)

PostgreSQL reads client authentication from the `postgres-hba` ConfigMap
(`gitops/apps/taskflow/postgres-hba.yaml`, `-c hba_file=` in `postgres-db.yaml`)
instead of the image-generated `pg_hba.conf` in PGDATA, which stays on the volume
unused. It replaces two defaults:

| Path | Before | Now |
|---|---|---|
| Pod network, `postgres` | password | **rejected** |
| Pod network, the three app roles | password, from any address | password, from `10.42.0.0/16` only |
| Any other role or address | password | rejected |
| Loopback (`kubectl port-forward` arrives here) | **trust, no password** | password |
| Unix socket (`kubectl exec`, probes, `apply-roles.sh`) | trust | trust |

So `postgres` is reachable only through the pod itself. Rejected attempts log
`FATAL: pg_hba.conf rejects connection for host ..., user ...`.

Rehearsed on 2026-12-18 with the pinned image, the Deployment's exact args, UID 70 and
a read-only root, on a Docker network with the pod CIDR plus one outside it. The same
results held on a fresh volume (initdb) and on an existing one (the production restart
path):

- From the pod network: `postgres` was rejected on both databases. The three app
  roles were accepted, the exporter also on the `postgres` database. A wrong password
  was refused.
- From outside the pod CIDR: every role was rejected.
- Inside the pod: the socket, `pg_isready` and loopback with a password worked;
  loopback without a password was refused.
- postgres_exporter v0.21.1 with `--auto-discover-databases` reported `pg_up 1` with no
  scrape error.
- Rollback and reload: without the `hba_file` arg PostgreSQL fell back to the PGDATA
  file and the old behaviour. An edited file applied with `pg_reload_conf()` and no
  restart.

Changing the file later: commit it; the mounted file updates within about a minute;
then `select pg_reload_conf()` and check `select * from pg_hba_file_rules where error is
not null` is empty. That needs no restart. Only adding or removing the `hba_file` arg
restarts PostgreSQL.

## Rollback

0. If `pg_hba` is in place, first revert its commit (PostgreSQL restarts on the PGDATA
   file): otherwise step 1 cannot work, because `postgres` is rejected over the network.
1. Revert the backend and exporter commits and let Flux roll them back to `postgres`.
2. `kubectl -n taskflow exec -i deploy/postgres-db -- psql -X -U postgres -d taskflow < scripts/postgres/rollback-roles.sql`
