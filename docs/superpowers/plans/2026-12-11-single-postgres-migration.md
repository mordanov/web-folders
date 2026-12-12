# Single PostgreSQL 18.7 Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build, rehearse, and operate the consolidation of all four VPS PostgreSQL clusters into one PostgreSQL 18.7 cluster without data loss or an unbounded rollback window.

**Architecture:** Keep `recipes-db` as the final stable service identity. A temporary `postgres-next` service uses a fresh volume and custom PG18.7 image with PostGIS and pgvector for rehearsal; final cutover adds `assistant-db`, `reminders2-db`, and Solfeo `postgres` aliases to the single `recipes-db` container. Logical dumps, explicit manifests, and rehearsed scripts replace physical data-directory upgrades.

**Tech Stack:** Docker Compose, PostgreSQL 18.7 client/server tools, POSIX shell/Bash, Python 3 standard library, pytest, S3-compatible object storage, GitHub Actions.

---

## Scope and Blocking Preconditions

Do not run any production step until:

- The committed design spec is unchanged and approved.
- A source checkout or confirmed edit access exists for Solfeo's
  `deploy/compose.prod.yaml` and deployment automation.
- The existing S3 backup bucket accepts an upload/download test.
- The VPS has at least 10 GB free at migration start.
- The final maintenance window is at least 60 minutes.
- A role inventory has identified every duplicate role and the selected
  authority for that role.

The Solfeo Compose change happens in its own repository after the source is
available. This plan owns the web-folders tooling and the coordinated VPS
cutover; it does not rewrite Solfeo application code.

## File Structure

**Create:**

- `postgres-shared/Dockerfile` — pinned PG18.7 image with PostGIS and pgvector.
- `postgres-shared/docker-entrypoint-initdb.d/10-validate-extensions.sh` —
  validates extension availability during a fresh-cluster smoke test.
- `compose.postgres-migration.yaml` — isolated rehearsal target and migration
  utility without production aliases.
- `postgres-migration/manifest.json` — immutable source/target database
  contract, including exclusions.
- `postgres-migration/validate_manifest.py` — validates manifest invariants.
- `postgres-migration/export-role-state.sql` — exports source role attributes,
  memberships, settings, and password verifiers without printing them.
- `postgres-migration/merge-role-state.py` — detects role collisions and emits
  one deterministic global-role restore script.
- `postgres-migration/transforms/recipes-merge-duplicate-categories.sql` —
  merges the two identical source category rows before post-data constraints.
- `scripts/postgres-migration/common.sh` — strict shell helpers and guards.
- `scripts/postgres-migration/inventory.sh` — records non-secret source and
  target state.
- `scripts/postgres-migration/dump-all.sh` — dumps globals and each manifest
  database.
- `scripts/postgres-migration/restore-all.sh` — restores merged globals and all
  approved databases.
- `scripts/postgres-migration/validate-target.sh` — checks target metadata and
  source/target fingerprints.
- `scripts/postgres-migration/cutover.sh` — freezes consumers, takes final
  dumps, swaps aliases, starts consumers, and validates.
- `scripts/postgres-migration/rollback.sh` — restores the old containers and
  aliases before cutover acceptance.
- `tests/postgres-migration/test_manifest.py` — contract tests.
- `tests/postgres-migration/test_role_merge.py` — role-collision tests.
- `tests/postgres-migration/test_command_plans.py` — asserts safe command and
  service lists without touching Docker.

**Modify:**

- `.github/workflows/deploy-vps.yml` — validates migration contracts and builds
  the shared PostgreSQL image in CI.
- `docker-compose.yaml` — ultimately replaces all PostgreSQL services with the
  shared target and aliases.
- `.env.example` — documents `SOLFEO_DATABASE_NETWORK` and shared-image
  variables without secrets.
- `deploy-one-db.sh` — verifies the shared service image and one-cluster
  contract after startup.
- `scripts/sync-app-db-users.sh` — removes obsolete PG16 wording and continues
  to enforce role passwords on the shared cluster.
- `documentation/onboarding.md` — describes PG18.7, available extensions, and
  the permanent `recipes-db` host.
- `sites.yaml` — ensures service dependencies point only to `recipes-db` after
  cutover.

---

### Task 1: Define the Migration Manifest Contract

**Files:**
- Create: `postgres-migration/manifest.json`
- Create: `postgres-migration/validate_manifest.py`
- Create: `tests/postgres-migration/test_manifest.py`

- [ ] **Step 1: Write the manifest contract test**

  Create tests that require:

  - Exactly four sources: recipes, assistant, reminders2, and Solfeo.
  - Exactly 24 restored application databases.
  - Unique `(target_database)` names.
  - Exactly one excluded database:
    `recipes-db:reminders2`.
  - `action == "archive-only"` for that duplicate.
  - No database named `postgres` is restored.
  - Every restored database has a source admin role, owner, target name, and
    extension list.
  - The role authority for `reminders2_user` is
    `web-folders-reminders2-db-1`.

  Run:

  ```bash
  python3 -m pytest tests/postgres-migration/test_manifest.py -q
  ```

  Expected: `FAIL` because the manifest and validator do not exist.

- [ ] **Step 2: Add the manifest**

  Use this source/target shape:

  ```json
  {
    "version": 1,
    "target": {
      "service": "recipes-db",
      "temporary_service": "postgres-next",
      "volume": "web-folders_shared_postgres_data",
      "version": "18.7"
    },
    "sources": [
      {
        "id": "recipes",
        "container": "web-folders-recipes-db-1",
        "admin_role": "recipes_user",
        "admin_database": "recipes",
        "databases": []
      }
    ],
    "role_authority": {
      "reminders2_user": "web-folders-reminders2-db-1"
    }
  }
  ```

  Populate the 23 `recipes` database records from the approved inventory:

  `archive`, `auth2db`, `authdb`, `budget`, `doc_forge`,
  `flying_search_bot`, `fuel_weather`, `google_timeline`, `home_resources`,
  `ideal_city`, `labels`, `mathracers`, `moviecatalog`, `news`, `poetry`,
  `portuguese_expenses`, `postgres`, `recipes`, `reminders`, `reminders2`,
  `servinga`, `ticket_manager`, `travelsearch`.

  Mark the `postgres` records `system`, the recipes `reminders2` record
  `archive-only`, and all remaining application records `restore`. Add the
  `assistant`, `reminders2`, and `solfeo` records from the other sources.

- [ ] **Step 3: Implement strict validation**

  `validate_manifest.py` must:

  - Parse JSON with no external dependencies.
  - Reject unknown top-level keys and unknown database actions.
  - Count restored databases exactly.
  - Reject duplicate target names.
  - Reject secrets, fields ending in `_password`, and values containing a
    connection string.
  - Exit nonzero with a specific path to the invalid field.

- [ ] **Step 4: Run manifest tests**

  Run:

  ```bash
  python3 -m pytest tests/postgres-migration/test_manifest.py -q
  ```

  Expected: `PASS`.

- [ ] **Step 5: Commit the contract**

  ```bash
  git add postgres-migration/manifest.json \
    postgres-migration/validate_manifest.py \
    tests/postgres-migration/test_manifest.py
  git commit -m "test: define PostgreSQL migration contract"
  ```

### Task 2: Add Role-Collision Merging

**Files:**
- Create: `postgres-migration/export-role-state.sql`
- Create: `postgres-migration/merge-role-state.py`
- Create: `tests/postgres-migration/test_role_merge.py`

- [ ] **Step 1: Write failing collision tests**

  Cover:

  - Two identical role names merge once.
  - Two different definitions fail unless `role_authority` selects one.
  - `reminders2_user` selects `web-folders-reminders2-db-1`.
  - `postgres` role rows are rejected from source globals.
  - A password verifier is not present in console output.
  - Membership and role settings survive merging.

  Run:

  ```bash
  python3 -m pytest tests/postgres-migration/test_role_merge.py -q
  ```

  Expected: `FAIL` because the merger does not exist.

- [ ] **Step 2: Add the role export SQL**

  The query must write JSONL from:

  - `pg_authid`
  - `pg_auth_members`
  - `pg_db_role_setting`

  Include role attributes, verifier, memberships, and database-specific
  settings. Exclude no rows except roles PostgreSQL requires internally.
  The exporter output file permissions must be `0600`.

- [ ] **Step 3: Implement deterministic role merging**

  Input: one role JSONL file per manifest source. Output: one SQL file for the
  target and a non-secret JSON collision report.

  SQL output uses existing verifiers as password values, quoted through
  PostgreSQL identifier/literal escaping. The merger never logs role verifiers.
  It rejects unresolved same-name/different-value conflicts.

- [ ] **Step 4: Run the role tests**

  ```bash
  python3 -m pytest tests/postgres-migration/test_role_merge.py -q
  ```

  Expected: `PASS`.

- [ ] **Step 5: Commit role-state tooling**

  ```bash
  git add postgres-migration/export-role-state.sql \
    postgres-migration/merge-role-state.py \
    tests/postgres-migration/test_role_merge.py
  git commit -m "feat: merge PostgreSQL source roles safely"
  ```

### Task 3: Build the Shared PostgreSQL 18.7 Image

**Files:**
- Create: `postgres-shared/Dockerfile`
- Create: `postgres-shared/docker-entrypoint-initdb.d/10-validate-extensions.sh`

- [ ] **Step 1: Build the base image**

  Start from the pinned PG18.7 pgvector image digest and install the pinned
  PGDG PostGIS 3.7 packages into that PostgreSQL installation. Verify:

  ```bash
  docker build -t web-folders-postgres:18.7 postgres-shared
  ```

- [ ] **Step 2: Test a clean PG18.7 cluster locally**

  ```bash
  docker run --rm -d --name postgres-shared-test \
    -e POSTGRES_PASSWORD=test-only \
    -e POSTGRES_USER=postgres \
    -e POSTGRES_DB=postgres \
    web-folders-postgres:18.7
  docker exec postgres-shared-test \
    psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
    -c "CREATE EXTENSION postgis;" \
    -c "CREATE EXTENSION vector;" \
    -c "SELECT version(), postgis_full_version(), extversion FROM pg_extension WHERE extname='vector';"
  ```

  Expected: server version 18.7, a PostGIS version compatible with 3.4.3
  objects, pgvector 1.0.0 or a reviewed compatible version, and `en_US.UTF-8`.

- [ ] **Step 3: Test collation and restart persistence**

  Create an `en_US.UTF-8` database with a b-tree text index, restart the
  container, run `REINDEX DATABASE`, and confirm the extension state remains
  available.

- [ ] **Step 4: Stop the local test container and commit**

  ```bash
  docker stop postgres-shared-test
  git add postgres-shared
  git commit -m "feat: add shared PostgreSQL 18.7 image"
  ```

### Task 4: Add Rehearsal Compose Stack

**Files:**
- Create: `compose.postgres-migration.yaml`
- Create: `postgres-migration/.gitignore`

- [ ] **Step 1: Define `postgres-next`**

  The override must:

  - Build `postgres-shared/Dockerfile`.
  - Use a new named volume.
  - Mount `postgres-migration` tooling read-only.
  - Join the web-folders network and external
    `solfeo-production_database` network.
  - Use a health check against a dedicated rehearsal database.
  - Expose no host port.
  - Use no production aliases.
  - Set `restart: "no"` so rehearsal containers cannot survive a host
    restart unnoticed.

- [ ] **Step 2: Add a migration utility service**

  Use the `web-folders-postgres:18.7` image plus mounted dump storage. The
  utility runs sleep only for interactive exec and has the same two networks.
  It is enabled by the `migration` profile.

- [ ] **Step 3: Validate both normal and rehearsal Compose configurations**

  Run:

  ```bash
  source .env
  docker compose -f docker-compose.yaml config >/dev/null
  docker compose -f docker-compose.yaml \
    -f compose.postgres-migration.yaml --profile migration config >/dev/null
  ```

  Expected: both commands succeed and the normal stack has only its current
  PostgreSQL services.

- [ ] **Step 4: Commit the isolated rehearsal stack**

  ```bash
  git add compose.postgres-migration.yaml postgres-migration/.gitignore
  git commit -m "ops: add isolated PostgreSQL migration stack"
  ```

### Task 5: Implement Inventory and Dump Tooling

**Files:**
- Create: `scripts/postgres-migration/common.sh`
- Create: `scripts/postgres-migration/inventory.sh`
- Create: `scripts/postgres-migration/dump-all.sh`
- Create: `tests/postgres-migration/test_command_plans.py`

- [ ] **Step 1: Add dry-run command-plan tests**

  Mock `docker exec`, `aws`, and `sha256sum`; assert that `--dry-run`:

  - Lists all four source containers.
  - Exports role state for all four.
  - Dumps 24 restored databases and one archive-only database.
  - Never dumps `postgres` maintenance databases.
  - Produces one checksum file per artifact.
  - Uploads under `postgres-migration/<timestamp>/`.
  - Never prints environment values or role verifiers.
  - Exits nonzero for an unknown container or missing S3 variables.

- [ ] **Step 2: Implement strict shell helpers**

  `common.sh` enables `set -Eeuo pipefail`, validates commands, parses the
  manifest through `validate_manifest.py`, and acquires a filesystem lock at
  `/tmp/web-folders-postgres-migration.lock`. It must support:

  ```bash
  PLAN_ONLY=1 scripts/postgres-migration/inventory.sh
  PLAN_ONLY=1 scripts/postgres-migration/dump-all.sh <timestamp>
  ```

  `PLAN_ONLY` prints shell-escaped commands and never connects or mutates.

- [ ] **Step 3: Implement the inventory**

  Record per database:

  - Server version.
  - Database owner, size, collation, and relation count.
  - Extensions and versions.
  - Active non-management connections.
  - Table/sequence/index counts.
  - Role-state JSONL.

  Write only JSON and plain metadata; never write passwords or row data.

- [ ] **Step 4: Implement dumps and S3 upload**

  Read the source bootstrap superuser password directly from the running
  container into an unlogged process environment. For each source, execute the
  PostgreSQL 18 client from the migration utility (which owns `/migration`)
  and connect over the attached network:

  ```bash
  source_password=$(docker exec "$container" \
    printenv POSTGRES_PASSWORD)
  docker compose -f docker-compose.yaml \
    -f compose.postgres-migration.yaml \
    --profile migration exec -T \
    -e PGPASSWORD="$source_password" migration-utility \
    pg_dump -h "$container" -U "$admin_role" -d "$database" \
    --format=custom --compress=9 \
    --file="/migration/$artifact.dump"
  unset source_password
  ```

  Export source role JSONL through the same utility. Generate SHA-256 checksums
  and upload every artifact with the admin-routine container's boto3 client
  over TLS using SigV4. Require a successful `head_object` with matching byte
  size before completing the upload. Keep final-cutover dumps local until
  validation succeeds.

- [ ] **Step 5: Run dry-run tests and commit**

  ```bash
  python3 -m pytest tests/postgres-migration/test_command_plans.py -q
  bash -n scripts/postgres-migration/*.sh
  PLAN_ONLY=1 scripts/postgres-migration/dump-all.sh rehearsal
  ```

  Expected: tests pass, `bash -n` passes, and the dry run includes all 25
  database dump commands (24 restore + 1 archive-only).

  ```bash
  git add scripts/postgres-migration \
    tests/postgres-migration/test_command_plans.py
  git commit -m "feat: inventory and dump PostgreSQL sources"
  ```

### Task 6: Implement Restore and Target Validation

**Files:**
- Create: `scripts/postgres-migration/restore-all.sh`
- Create: `scripts/postgres-migration/validate-target.sh`
- Modify: `tests/postgres-migration/test_command_plans.py`

- [ ] **Step 1: Add restore-plan tests**

  Assert:

  - Globals merge runs before databases are created.
  - The target starts empty.
  - The stale recipes `reminders2` dump is never restored.
  - Each restore database uses its manifest owner.
  - Restore uses `ON_ERROR_STOP` and fails on `pg_restore` exit codes.
  - `ANALYZE` runs for each database.
  - Extension versions and relation counts are checked after restore.
  - The validation report is JSON without secret values.

- [ ] **Step 2: Implement restore**

  Restore order:

  1. Create roles from merged global state.
  2. Create target databases with source owners and collations.
  3. Create extensions required by each database.
  4. Restore each custom-format dump.
  5. Restore grants and sequence state included in the dump.
  6. Run `ANALYZE`.

  Restore `recipes` with separate `pre-data`, `data`, and `post-data` sections.
  Between `data` and `post-data`, execute
  `postgres-migration/transforms/recipes-merge-duplicate-categories.sql`.
  The transform locks the affected tables, verifies category IDs 13/27 remain
  byte-identical with no overlapping recipe links, remaps category 27 links to
  13, deletes category 27, and aborts on every mismatch.

  `pg_restore` must not use `--no-owner`; ownership is an acceptance
  requirement. On any nonzero status, stop and retain all dump artifacts.

- [ ] **Step 3: Implement validation**

  Compare each source inventory record to target by database:

  - User relation count.
  - Extension presence.
  - Schema and table names.
  - Sequence last values.
  - Owner and grants.
  - Representative checksums supplied by the operator for agreed tables.

  Require valid PostGIS queries in `ideal_city` and vector index/column access
  in `assistant`.

- [ ] **Step 4: Run unit and dry-run checks**

  ```bash
  python3 -m pytest tests/postgres-migration -q
  PLAN_ONLY=1 scripts/postgres-migration/restore-all.sh rehearsal
  PLAN_ONLY=1 scripts/postgres-migration/validate-target.sh rehearsal
  ```

  Expected: all tests pass and command plans show exactly 24 restores.

- [ ] **Step 5: Commit restore tooling**

  ```bash
  git add scripts/postgres-migration/restore-all.sh \
    scripts/postgres-migration/validate-target.sh \
    tests/postgres-migration/test_command_plans.py
  git commit -m "feat: restore and validate shared PostgreSQL target"
  ```

### Task 7: Implement Guarded Cutover and Rollback

**Files:**
- Create: `scripts/postgres-migration/cutover.sh`
- Create: `scripts/postgres-migration/rollback.sh`
- Modify: `tests/postgres-migration/test_command_plans.py`

- [ ] **Step 1: Add safety tests**

  Dry-run output must prove:

  - No volume deletion command is present.
  - All web-folders database consumers stop before final dumps.
  - Solfeo backend, workers, and schedulers stop before final dumps.
  - Every source reports zero non-management connections before cutover.
  - Old PostgreSQL containers stop before production aliases start.
  - Final dumps and S3 checks finish before aliases move.
  - Rollback never starts the target with production aliases.
  - `--accept` is required to allow normal writes to continue.

- [ ] **Step 2: Implement web-folders consumer lists**

  Derive web-folders DB consumers from `sites.yaml` plus the explicit
  assistant, reminders2, pgview, and `db-password-sync` services. Validate that
  every listed service exists in `docker compose config --services`.

- [ ] **Step 3: Implement Solfeo consumer operations**

  Use the Solfeo working directory from `SOLFEO_DEPLOY_DIR`. Require its
  Compose files and stop all backend/worker processes except PostgreSQL.
  Derive service names with `docker compose config --services`; reject an
  unexpected PostgreSQL service name rather than guessing.

- [ ] **Step 4: Implement cutover state transitions**

  The script must persist a state file at
  `/var/lib/web-folders/postgres-migration/state.json` with:

  `started_at`, `current_step`, `final_dump_prefix`, `source_checksums`,
  `target_checksums`, and `accepted`.

  It exits before each irreversible transition unless `--confirm
  <exact-step-name>` is provided by the operator. Final target acceptance
  requires `--accept`.

- [ ] **Step 5: Implement rollback**

  Rollback:

  1. Stops all consumers.
  2. Stops and detaches `recipes-db`.
  3. Restarts all four original PostgreSQL containers.
  4. Waits for health checks.
  5. Restarts consumers.
  6. Runs source application health checks.

  Reject rollback after `state.json.accepted == true`.

- [ ] **Step 6: Verify and commit**

  ```bash
  python3 -m pytest tests/postgres-migration -q
  bash -n scripts/postgres-migration/*.sh
  PLAN_ONLY=1 scripts/postgres-migration/cutover.sh
  PLAN_ONLY=1 scripts/postgres-migration/rollback.sh
  ```

  ```bash
  git add scripts/postgres-migration/cutover.sh \
    scripts/postgres-migration/rollback.sh \
    tests/postgres-migration/test_command_plans.py
  git commit -m "ops: add guarded PostgreSQL cutover and rollback"
  ```

### Task 8: Finalize the Single-Instance Compose Topology

**Files:**
- Modify: `docker-compose.yaml`
- Modify: `deploy-one-db.sh`
- Modify: `scripts/sync-app-db-users.sh`
- Modify: `sites.yaml`
- Modify: `.env.example`
- Modify: `documentation/onboarding.md`

- [ ] **Step 1: Convert `recipes-db` to the final target**

  Change only after the rehearsal is repeatable:

  - Build/use `postgres-shared`.
  - Switch to the fresh `shared_postgres_data` volume.
  - Mount the new volume at `/var/lib/postgresql` and leave the PG18 entrypoint
    to use its versioned `/var/lib/postgresql/18/docker` subdirectory.
  - Add web-folders network aliases `assistant-db` and `reminders2-db`.
  - Join `solfeo-production_database` with alias `postgres`.
  - Remove old `assistant-db` and `reminders2-db` services.

- [ ] **Step 2: Update dependencies**

  Change assistant and reminders services to depend on `recipes-db:
  service_healthy`. Keep existing application URLs unchanged so aliases are
  proven by the cutover.

- [ ] **Step 3: Update deployment guards**

  `deploy-one-db.sh` must query:

  ```sql
  SELECT version(), count(*)
  FROM pg_database
  WHERE datname NOT IN ('template0', 'template1', 'postgres');
  ```

  It fails if the server version is not 18.7 or database count is not 24 after
  the cutover.

- [ ] **Step 4: Update documentation and example environment**

  Document:

  - `SOLFEO_DATABASE_NETWORK=solfeo-production_database`
  - One PostgreSQL instance named `recipes-db`
  - Available PostGIS and pgvector versions
  - The prohibition on overriding `PGDATA` or changing the parent-volume mount

- [ ] **Step 5: Validate the future topology without deploying it**

  ```bash
  python3 -m pytest tests/postgres-migration -q
  docker compose -f docker-compose.yaml config >/dev/null
  docker compose -f docker-compose.yaml \
    config --format json > /tmp/web-folders-compose.json
  python3 -c 'import json; c=json.load(open("/tmp/web-folders-compose.json")); assert "recipes-db" in c["services"]; assert "assistant-db" not in c["services"]; assert "reminders2-db" not in c["services"]'
  ```

- [ ] **Step 6: Commit, tag, and do not deploy yet**

  Commit this topology on a dedicated migration branch:

  ```bash
  git add docker-compose.yaml deploy-one-db.sh scripts/sync-app-db-users.sh \
    sites.yaml .env.example documentation/onboarding.md
  git commit -m "ops: finalize single PostgreSQL topology"
  ```

### Task 9: Add CI Verification

**Files:**
- Modify: `.github/workflows/deploy-vps.yml`

- [ ] **Step 1: Add migration contract tests**

  Before Compose validation, run:

  ```bash
  python3 -m pip install pytest
  python3 -m pytest tests/postgres-migration -q
  python3 postgres-migration/validate_manifest.py \
    postgres-migration/manifest.json
  ```

- [ ] **Step 2: Build the shared image and smoke-test extensions**

  Build `postgres-shared/Dockerfile`, start a CI container, create PostGIS and
  vector extensions, and assert server version starts with `PostgreSQL 18.7`.

- [ ] **Step 3: Validate the migration overlay**

  Add `docker compose ... -f compose.postgres-migration.yaml --profile
  migration config` to `validate-config`.

- [ ] **Step 4: Run workflow locally where possible**

  Run the same Compose and pytest commands locally. Expected: pass.

- [ ] **Step 5: Commit**

  ```bash
  git add .github/workflows/deploy-vps.yml
  git commit -m "ci: verify PostgreSQL migration tooling"
  ```

### Task 10: Execute Two Rehearsals on the VPS

**No source-code files.**

- [ ] **Step 1: Deploy migration tooling without the final topology**

  Merge only Tasks 1-7 and Task 9 to `main`. Confirm the normal deploy keeps
  all four original PostgreSQL services running.

- [ ] **Step 2: Start `postgres-next`**

  On the VPS:

  ```bash
  cd "$VPS_WEB_FOLDERS_DIR"
  docker compose -f docker-compose.yaml \
    -f compose.postgres-migration.yaml \
    --profile migration up -d postgres-next migration-utility
  docker compose -f docker-compose.yaml \
    -f compose.postgres-migration.yaml \
    --profile migration ps postgres-next
  ```

  Expected: one healthy `postgres-next` with a fresh volume and no conflict
  aliases.

- [ ] **Step 3: Capture rehearsal inventory and dumps**

  Run:

  ```bash
  scripts/postgres-migration/inventory.sh rehearsal-1
  scripts/postgres-migration/dump-all.sh rehearsal-1
  ```

- [ ] **Step 4: Restore and validate**

  ```bash
  scripts/postgres-migration/restore-all.sh rehearsal-1
  scripts/postgres-migration/validate-target.sh rehearsal-1
  ```

  Expected: 24 databases, valid owners, all extensions, and no source/target
  structural mismatches.

- [ ] **Step 5: Exercise applications against `postgres-next`**

  In an isolated network or with temporary command-level environment
  overrides, run each critical application's health/migration path against
  `postgres-next`. Do not change production DNS aliases.

- [ ] **Step 6: Destroy only the rehearsal target volume**

  Delete `postgres-next` and `web-folders_shared_postgres_data` after saving
  the report, then repeat Steps 2-5 with a second clean volume and timestamp
  `rehearsal-2`.

- [ ] **Step 7: Accept the rehearsal**

  Rehearsal is accepted only when:

  - Both runs complete with no manual repair.
  - Measured combined dump/restore time leaves at least 15 minutes for
    validation inside the maintenance window.
  - The S3 artifacts are downloadable and restorable.
  - All four source clusters remain healthy and unchanged.

### Task 11: Execute Production Cutover

**No source-code commit during the maintenance window.**

- [ ] **Step 1: Freeze the exact revisions**

  Record web-folders HEAD, Solfeo release SHA, all PostgreSQL image digests,
  target image digest, and dump timestamp.

- [ ] **Step 2: Confirm preconditions**

  Run the cutover script in plan-only mode and manually verify:

  - 13+ GB free before building the final target.
  - All four source containers healthy.
  - S3 upload/download test succeeds.
  - Final target image digest matches rehearsal.
  - The final Compose topology has no old PostgreSQL services.

- [ ] **Step 3: Stop consumers and take final dumps**

  Run:

  ```bash
  scripts/postgres-migration/cutover.sh \
    --timestamp "$(date -u +%Y%m%dT%H%M%SZ)" \
    --confirm stop-consumers \
    --confirm final-dumps \
    --confirm restore-target
  ```

  Stop after restore and validation. Keep aliases on old sources.

- [ ] **Step 4: Switch aliases**

  Run the exact deployment of the Task 8 topology, then:

  ```bash
  scripts/postgres-migration/cutover.sh \
    --confirm stop-sources \
    --confirm expose-target-aliases \
    --confirm start-consumers
  ```

- [ ] **Step 5: Validate production**

  Require:

  - All application health checks.
  - 24 target databases.
  - Expected active connection distribution.
  - No active clients on source containers.
  - Representative read/write checks for all active services.
  - PostGIS and pgvector checks.

- [ ] **Step 6: Accept or roll back**

  If any blocking check fails:

  ```bash
  scripts/postgres-migration/rollback.sh
  ```

  If all checks pass:

  ```bash
  scripts/postgres-migration/cutover.sh --accept
  ```

### Task 12: Decommission After Seven Days

**Files:**
- Modify: Solfeo authoritative `deploy/compose.prod.yaml` (in its repository).
- Modify: Solfeo deployment verification tests/config.
- Modify: `docs/superpowers/specs/2026-12-11-single-postgres-migration-design.md`
  only if observed facts change.

- [ ] **Step 1: Observe for seven days**

  Verify daily:

  - Application errors.
  - PostgreSQL health and connection counts.
  - Backup jobs.
  - No source-container connections.
  - VPS disk trend.

- [ ] **Step 2: Remove Solfeo's old PostgreSQL service**

  In the authoritative Solfeo repository, remove the PostgreSQL service only
  after its deployment has been proven to use the shared network and
  `postgres` alias. Ensure the Solfeo Compose config still starts every other
  service successfully.

- [ ] **Step 3: Remove old containers**

  Stop and remove:

  - `web-folders-recipes-db-1`'s old generation.
  - `web-folders-assistant-db-1`.
  - `web-folders-reminders2-db-1`.
  - `solfeo-production-postgres-1`.

  Do not delete volumes in this step.

- [ ] **Step 4: Verify backups again**

  Download and restore the latest target S3 dump in a disposable PG18.7
  volume. Run PostGIS and vector checks.

- [ ] **Step 5: Explicitly approve volume deletion**

  After restore verification and seven healthy days, obtain explicit approval
  for these exact volumes:

  - `web-folders_recipes_postgres_data`
  - `web-folders_assistant-db-data`
  - `web-folders_reminders2_postgres_data`
  - `solfeo-production_postgres_data`

- [ ] **Step 6: Delete and verify**

  Delete only the four approved volumes, then verify:

  ```bash
  docker ps --format '{{.Names}} {{.Image}}' | grep -E 'postgres|postgis|pgvector'
  docker volume ls --format '{{.Name}}' | grep -E 'postgres|assistant-db'
  ```

  Expected: exactly one shared PostgreSQL container and no old PostgreSQL
  volume names.

---

## Final Verification Matrix

| Requirement | Verification |
| --- | --- |
| One PostgreSQL server | `docker ps` shows exactly one PostgreSQL-like container |
| PG18.7 | `SELECT version()` starts with PostgreSQL 18.7 |
| 24 application databases | Manifest count and `pg_database` count both equal 24 |
| Correct extension state | PostGIS, vector, pgcrypto, uuid-ossp smoke tests pass |
| Role/ownership integrity | Every target database owner matches manifest |
| No lost sequences | Source/target sequence values match for all sequenced tables |
| No old clients | Source containers are stopped; target connection report matches expected services |
| Recoverable backup | Latest S3 dump restores into a disposable cluster |
| Reversible cutover | Rollback is available and volumes retained before acceptance |
| Bounded decommission | Old volumes removed only after seven healthy days and explicit approval |
