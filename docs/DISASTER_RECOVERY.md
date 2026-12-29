# TaskFlow disaster recovery

The first recovery target is bookings and other PostgreSQL data. A Proxmox VM
backup alone excludes the CSI volumes (`backup=0`).

## Off-host PostgreSQL backup

1. Choose a machine and backup storage independent of the Proxmox host. On that
   machine install `kubectl` and `age`, and configure an operator kubeconfig for
   the intended cluster. The job executes `pg_dump` in the PostgreSQL pod, so
   treat its Kubernetes credentials as privileged and protect them accordingly.
2. Generate a dedicated backup age identity using `age-keygen` on a trusted
   machine. Escrow the private identity off-host and put only its public
   recipient on the scheduler. Separately escrow the SOPS private identity, k3s
   server token, and provisioning inputs needed to recreate the cluster. Confirm
   they are recoverable even if the Proxmox host and your workstation are lost.
3. Run this from the backup machine, then schedule the same command daily with
   its system scheduler. Give the scheduler an explicit `KUBECONFIG` path. Use
   absolute paths, set a run timeout, and use an existing destination directory
   on storage that supports hard links. If using a network mount, require that mount
   first so a disconnected share cannot silently receive backups on a local disk.

   ```bash
   scripts/postgres/backup.sh "$KUBE_CONTEXT" "$BACKUP_DIR" "$BACKUP_AGE_RECIPIENT"
   ```

The command writes only an encrypted archive, prints its path on success, and
leaves previous archives intact if the dump or encryption fails. Configure
retention on the destination (start with 14 daily copies). From outside the
cluster, alert on job failure or when there is no completed archive newer than
26 hours; Alertmanager inside the cluster cannot cover a complete cluster outage.

Initial targets: **24-hour database RPO** with successful daily backups,
**4-hour RTO** for the database and application. The RTO is a target until a
timed full rebuild demonstrates it. Telemetry history and Grafana's local
database are outside this backup.

## Restore drill

Use an isolated PostgreSQL server and client tools of the same major version,
with an empty `taskflow` database and no route from production workloads. On a
replacement cluster, hold the backend rollout until the archive has been
restored; Flyway must not initialize the target first.

1. Retrieve an archive from the off-host store and the backup age identity from
   escrow. Copy them to the restore environment. Export `PGHOST` and
   `PGPORT` for the **disposable** server, with `postgres` access to `taskflow`.
2. Recreate roles using the SOPS Secret file for the environment. Cluster-level
   roles are not part of a `pg_dump` archive; use the passwords that the replacement
   workloads will use. For a database outside Kubernetes:

   ```bash
   PSQL='psql -X -U postgres -d taskflow' scripts/postgres/apply-roles.sh --bootstrap
   ```

3. Restore the archive. `RESTORE_SCRATCH` is an existing directory on protected,
   encrypted storage. The script decrypts the whole archive to a private file there
   first, and stops before touching the database if that fails; then it restores in
   one transaction, applies and verifies the runtime roles, and removes the file.

   ```bash
   scripts/postgres/restore.sh "$ARCHIVE" "$BACKUP_AGE_IDENTITY" "$RESTORE_SCRATCH"
   ```

4. Verify the newest committed data and the presence of Flyway history as
   `postgres`. Check that the runtime role can read application data and cannot
   read Flyway history. For a complete recovery drill, start the pinned backend
   in the isolated environment and smoke-test the booking workflow. Record the
   archive timestamp, elapsed restore time, and whether the targets were met.
   Repeat after a database major upgrade, backup key rotation, or destination change.

For a replacement node, complete the [bootstrap verification](../gitops/FLUX_BOOTSTRAP.md#5-verify)
before resuming normal traffic. Use [WAF runbook Stage 0](TASKFLOW_WAF_RUNBOOK.md#stage-0-verify-the-envoy-peer-address)
to check the Envoy peer address and Stage 1 to update both WAFs if the address
changed. Always verify client-IP attribution on both routes using Stage 2.

Off-host backups of the VM and other PVCs, point-in-time database recovery,
and whole-cluster restore testing remain tracked under
[REL-02](BACKLOG.md#reliability).
