# Single PostgreSQL 18.7 Migration Design

## Goal

Consolidate all PostgreSQL workloads on the VPS into one PostgreSQL 18.7
cluster. Applications retain separate databases and roles; consolidation means
one server process and data volume, not one shared application schema.

The cutover may require 30-120 minutes of planned maintenance.

## Approved Constraints

- The target is PostgreSQL 18.7.
- Scope includes all four PostgreSQL containers currently running on the VPS:
  - `web-folders-recipes-db-1`
  - `web-folders-assistant-db-1`
  - `web-folders-reminders2-db-1`
  - `solfeo-production-postgres-1`
- All application databases are migrated except the inactive duplicate
  `reminders2` in `recipes-db`. That duplicate is dumped to the existing
  S3-compatible backup destination and then excluded from the target restore.
- Existing application roles, ownership, and passwords are preserved.
- The final migration uses a coordinated logical dump and restore.
- Old clusters and volumes remain stopped and intact for seven days after a
  successful cutover.
- The maintenance date is scheduled only after a successful rehearsal.

## Current State

| Source | Version | Application databases | Special extensions |
| --- | --- | ---: | --- |
| `web-folders-recipes-db-1` | 16.4, Debian | 22, including the inactive duplicate `reminders2` | PostGIS 3.4.3 in `ideal_city`; pgcrypto; uuid-ossp |
| `web-folders-assistant-db-1` | 16.16, Debian | 1 | pgvector 1.0.0 |
| `web-folders-reminders2-db-1` | 18.7, Alpine | 1 | None |
| `solfeo-production-postgres-1` | 17.11, Alpine | 1 | None |

The target therefore contains 24 application databases. The per-cluster
`postgres` maintenance databases are not migrated as application data.

The sources total approximately 600 MB at the inventory time. The VPS has
approximately 13 GB available, so backups, images, and the new data volume fit,
but disk space remains a mandatory preflight gate.

The source `recipes` database contains two byte-identical
`recipe_categories` rows (`id=13` and `id=27`) despite its valid unique
constraint. Rehearsal also contains a guarded transform that preserves the
older category, remaps the five references from 27 to 13, deletes 27, and runs
before PostgreSQL restores the post-data constraints.

## Architecture

### Target Cluster

Create one fresh PostgreSQL 18.7 cluster with:

- One dedicated persistent volume.
- One database and non-superuser owner role per application.
- One controlled superuser role.
- No host-published PostgreSQL port.
- A health check against the maintenance database.
- Explicit resource limits and restart policy.
- Startup configuration for the expected connection count.
- TLS-protected, access-controlled logical dumps in the existing S3-compatible
  backup destination.

Build a pinned, reproducible image for the target. It must provide compatible
PostGIS and pgvector implementations on PostgreSQL 18.7. The exact dependency
versions are selected during implementation and must successfully restore:

- `ideal_city`, including all PostGIS objects and representative spatial
  queries.
- `assistant`, including vector columns, indexes, and representative vector
  queries.
- `pgcrypto` and `uuid-ossp`.

Do not copy or mount any existing PGDATA directory into the target. The sources
span PostgreSQL 16, 17, and 18 with Debian and Alpine collations, so a physical
data-directory migration is not valid.

### Networks and Service Names

Manage the target cluster from the web-folders Compose project and attach it to:

- The web-folders default network.
- The external `solfeo-production` database network.

Preserve current service discovery during cutover through aliases:

| Network | Aliases |
| --- | --- |
| web-folders | `recipes-db`, `assistant-db`, `reminders2-db` |
| Solfeo production | `postgres` |

The old PostgreSQL containers must be stopped before the target exposes these
aliases, preventing ambiguous Docker DNS answers.

### Ownership and Roles

Restore roles before databases. Because source clusters have independent global
role namespaces, the restore tooling must merge them deterministically:

- A role name is created once in the target.
- Compatible attributes are preserved.
- Existing source authentication data is copied without being printed.
- The target `postgres` superuser is created only from its planned target
  configuration.
- The active `reminders2_user` definition comes from
  `web-folders-reminders2-db-1`; the stale source definition from
  `recipes-db` is ignored.
- Any other role collision is a preflight failure until explicitly resolved.

Application database owners and grants are restored as source state and are
validated before clients start.

## Considered Approaches

### 1. Fresh logical dump and restore — selected

Build a clean PG18.7 cluster, rehearse logical restores, freeze application
writes, take final dumps, and switch all consumers.

This is the simplest safe approach for four heterogeneous clusters, collations,
and extension sets. It fits the approved 30-120 minute maintenance window.

### 2. Logical replication and final delta — not selected

This could reduce downtime but requires custom handling for DDL, sequences,
large objects, extensions, role state, and per-source publication/subscription
setup. The approved maintenance window does not justify the added failure
modes.

### 3. Physical `pg_upgrade`, then merge — not selected

`pg_upgrade` can upgrade each cluster, but cannot merge independent clusters.
It would still require a logical consolidation step and is unsuitable for the
Alpine/Debian and extension-version differences.

## Migration Procedure

### Phase 1: Preflight

1. Reconcile deployed Compose state with `docker-compose.yaml`. The assistant
   service is defined in source control; verify that the deployed block,
   image digest, environment, and volume match the reviewed source.
2. Obtain the authoritative Solfeo production Compose files from
   `/home/deploy/solfeo-production/releases/...` or its source repository.
3. Freeze the exact source-container list and database list.
4. Inventory roles, attributes, memberships, database ACLs, large objects,
   sequence values, extension versions, and collation state.
5. Confirm there is enough free disk space for source dumps, compressed local
   copies, the target image, and target volume.
6. Confirm the existing S3-compatible bucket, prefix, retention, and restore
   procedure. Do not put credentials in repository files or logs.
7. Capture a full off-host logical backup and prove one database can be
   downloaded and restored from it.
8. Record the complete set of clients and background workers that can write to
   each source cluster.
9. Resolve every role-name collision before the rehearsal is accepted.

### Phase 2: Build and Test the Target

1. Add a pinned PG18.7 image build containing the validated PostGIS and
   pgvector versions.
2. Add a new isolated volume for the target cluster.
3. Add startup scripts for target roles and databases without embedding
   secrets.
4. Start the target under a temporary name and without production network
   aliases.
5. Test:
   - PG18.7 server version.
   - PostGIS and pgvector extension creation.
   - Authentication.
   - Persistence across container restart.
   - Expected collation availability.
   - Resource and connection limits.

### Phase 3: Rehearsal

1. Take source dumps while applications remain online. These dumps are for
   rehearsal, not final cutover.
2. Restore roles, then all 24 application databases.
3. Restore database owners, privileges, sequences, extension objects, large
   objects, and collation-sensitive indexes.
4. For `recipes`, run the duplicate-category transform after table data and
   before post-data constraints. Abort if the two rows, bytes, or reference
   overlap differ from the inventory.
5. Run `ANALYZE` on every restored database.
6. Compare source and target:
   - Database and relation counts.
   - Extension names and compatible versions.
   - Owners and role attributes.
   - Table and sequence counts.
   - Representative application query results.
   - Index and constraint validity.
6. Run PostGIS and pgvector-specific smoke queries.
7. Start representative application containers against the rehearsal target.
8. Run application schema migrations in a rehearsal environment if the
   applications normally run them at startup.
9. Measure dump, restore, role-merge, and startup duration. The measured
   sequence must fit within the 30-120 minute window.

The rehearsal is complete only when it has passed twice without manual repair.

### Phase 4: Cutover

1. Announce the maintenance window.
2. Confirm source and S3 backups are healthy.
3. Confirm available disk space.
4. Stop all database consumers in both Compose projects, including API,
   scheduler, worker, bot, importer, migration, and background-job containers.
5. Verify every source has no non-management application connections.
6. Take final logical dumps and global-role backups from all four sources.
7. Upload over TLS and verify dump artifacts in S3.
8. Restore roles and all 24 databases into the prepared PG18.7 target.
9. Apply/verify database owners, grants, extensions, and sequence state.
10. Run `ANALYZE` and all automated integrity checks.
11. Stop all four source PostgreSQL containers. Do not remove their volumes.
12. Start or expose the target cluster with the approved production aliases.
13. Start clients in dependency order: migrations, APIs, workers/schedulers,
    bots/importers, then frontends.
14. Verify health endpoints, logs, database connections, and representative
    reads/writes.
15. Confirm no consumer is connected to an old source.
16. End maintenance only after every acceptance criterion passes.

### Phase 5: Rollback

Rollback is permitted before the cutover is accepted or if a blocking failure
appears during initial smoke testing.

1. Stop all consumers.
2. Stop the target cluster and remove its production aliases.
3. Restart the four original PostgreSQL containers with their original
   volumes.
4. Start consumers with their original database hostnames and verify health.
5. Preserve target dumps and logs for diagnosis.

Rollback must not be attempted after accepting normal post-cutover writes
unless a deliberate data reconciliation plan is written and approved. After
acceptance, failures are fixed forward.

### Phase 6: Retention and Decommissioning

Keep all four old PostgreSQL containers stopped and their volumes untouched for
seven days.

During the retention period:

- Monitor application and PostgreSQL errors.
- Monitor connection counts and query failures.
- Verify S3 backup creation and restoreability.
- Confirm no undeclared application depends on an old container or volume.

After seven healthy days:

1. Reconfirm that a complete target backup is restorable.
2. Remove old PostgreSQL service definitions from both Compose projects.
3. Remove old containers.
4. Remove `recipes_postgres_data`, `assistant-db-data`,
   `reminders2_postgres_data`, and `solfeo-production_postgres_data` only after
   explicit deletion approval.
5. Preserve the final pre-decommission S3 dumps according to the normal
   retention policy.

## Verification and Acceptance Criteria

The migration is accepted when:

- Exactly one PostgreSQL server container is running on the VPS.
- The server reports PostgreSQL 18.7.
- The target contains all 24 approved application databases.
- The inactive duplicate `reminders2` exists only in a verified S3 backup.
- All target databases have the expected owner and grants.
- PostGIS, pgvector, pgcrypto, and uuid-ossp restore and operate correctly.
- All application schema migrations and health checks pass.
- All expected APIs, workers, bots, importers, schedulers, and Solfeo components
  use the target.
- No client has an active connection to an old PostgreSQL container.
- Representative read/write operations succeed for every active application.
- A post-migration logical backup is created and successfully test-restored.
- Old volumes remain available for seven days.

## Security and Operational Rules

- Never commit database passwords, S3 credentials, dump files, or sanitized
  environment exports.
- Do not print connection strings or role password hashes to migration logs.
- Restrict dump permissions and require TLS in transit. Confirm provider-side
  at-rest encryption before the final cutover; otherwise add client-side
  encryption before any production dump is uploaded.
- Do not delete a source volume as part of a cutover command.
- Every production mutation uses an explicit service/database list.
- Stop on the first failed preflight, restore, integrity, or smoke-test gate.

## Implementation Inputs Still Required

The design is approved, but implementation must first obtain:

1. Authoritative Solfeo production Compose source or confirmed edit access.
2. A reusable local/CI path for building and publishing the pinned target
   PostgreSQL image.
3. Read-only role and ACL inventories for collision validation.
4. A test account for each critical application, or agreed representative
   smoke-test endpoints.
5. A maintenance owner and notification channel when the final window is
   scheduled.
