import os
import shutil
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
INVENTORY = ROOT / "scripts" / "postgres-migration" / "inventory.sh"
DUMP_ALL = ROOT / "scripts" / "postgres-migration" / "dump-all.sh"
RESTORE_ALL = ROOT / "scripts" / "postgres-migration" / "restore-all.sh"
VALIDATE_TARGET = ROOT / "scripts" / "postgres-migration" / "validate-target.sh"
CUTOVER = ROOT / "scripts" / "postgres-migration" / "cutover.sh"
ROLLBACK = ROOT / "scripts" / "postgres-migration" / "rollback.sh"
DEPLOY_ONE_DB = ROOT / "deploy-one-db.sh"
SITES_LIB = ROOT / "scripts" / "sites-lib.sh"
SYNC_APP_DB_USERS = ROOT / "scripts" / "sync-app-db-users.sh"


def run_plan_only(script: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
    environment = os.environ.copy()
    environment["PLAN_ONLY"] = "1"
    return subprocess.run(
        [str(script), *arguments],
        cwd=ROOT,
        env=environment,
        check=False,
        capture_output=True,
        text=True,
    )


def test_inventory_plan_covers_every_manifest_database_and_role_export():
    result = run_plan_only(INVENTORY, "inventory-test")

    assert result.returncode == 0, result.stderr
    assert result.stdout.count("PLAN inventory source=") == 4
    assert result.stdout.count("PLAN role export source=") == 4
    assert result.stdout.count("PLAN database inventory") == 29
    assert "web-folders-recipes-db-1" in result.stdout
    assert "solfeo-production-postgres-1" in result.stdout
    assert "PGPASSWORD" not in result.stdout


def test_dump_plan_has_exact_restore_archive_and_skip_counts():
    result = run_plan_only(DUMP_ALL, "dump-test")

    assert result.returncode == 0, result.stderr
    assert result.stdout.count("PLAN role export source=") == 4
    assert result.stdout.count("PLAN role checksum artifact=") == 4
    assert result.stdout.count("PLAN role upload artifact=") == 8
    assert result.stdout.count("PLAN dump database=") == 25
    assert result.stdout.count("PLAN skip system database=") == 4
    assert result.stdout.count("action=restore") == 24
    assert result.stdout.count("action=archive-only") == 1
    assert result.stdout.count("PLAN database upload artifact=") == 25
    assert result.stdout.count("PLAN checksum upload artifact=") == 25
    assert result.stdout.count("boto3 upload_file") == 58
    assert "web-folders-recipes-reminders2-legacy.dump" in result.stdout
    assert "reminders2.dump" in result.stdout
    assert "PGPASSWORD" not in result.stdout
    assert "POSTGRES_PASSWORD" not in result.stdout


def test_real_dump_mode_fails_before_docker_when_s3_is_not_configured():
    environment = os.environ.copy()
    for name in (
        "BACKUP_S3_BUCKET",
        "BACKUP_S3_ACCESS_KEY",
        "BACKUP_S3_SECRET_KEY",
    ):
        environment.pop(name, None)

    result = subprocess.run(
        [str(DUMP_ALL), "must-not-run"],
        cwd=ROOT,
        env=environment,
        check=False,
        capture_output=True,
        text=True,
    )

    assert result.returncode != 0
    assert "BACKUP_S3_BUCKET is required" in result.stderr
    assert "docker compose" not in result.stdout


def test_s3_upload_streams_without_docker_cp():
    common = (ROOT / "scripts" / "postgres-migration" / "common.sh").read_text()
    uploader = (ROOT / "postgres-migration" / "upload-s3.py").read_text()

    assert 'docker cp "$local_path"' not in common
    assert 'cat "$local_path"' in common
    assert "upload_file(" in uploader
    assert "upload_fileobj" not in uploader
    assert 'signature_version="s3v4"' in uploader
    assert "ServerSideEncryption" not in uploader


def test_manifest_loops_use_a_stdin_isolated_file_descriptor():
    scripts = [
        ROOT / "scripts" / "postgres-migration" / name
        for name in (
            "inventory.sh",
            "dump-all.sh",
            "restore-all.sh",
            "validate-target.sh",
            "cutover.sh",
        )
    ]

    for script in scripts:
        content = script.read_text()
        assert "read -r -u 3" in content
        assert "done 3< <(manifest_" in content
        assert "done < <(manifest_" not in content


def test_restore_plan_covers_exact_target_database_set_and_extensions():
    result = run_plan_only(RESTORE_ALL, "restore-test")

    assert result.returncode == 0, result.stderr
    assert result.stdout.count("PLAN verify checksum") == 29
    assert result.stdout.count("PLAN merge role state") == 1
    assert result.stdout.count("PLAN create database=") == 24
    assert result.stdout.count("PLAN restore database=") == 24
    assert "PLAN split restore database=recipes sections=pre-data,data,post-data" in (
        result.stdout
    )
    assert "PLAN transform database=recipes name=merge-duplicate-categories" in (
        result.stdout
    )
    assert result.stdout.count("PLAN apply role settings") == 1
    assert result.stdout.count("PLAN analyze database=") == 24
    assert "web-folders-recipes-reminders2-legacy" not in result.stdout
    assert "PLAN restore database=reminders2" in result.stdout


def test_deploy_expected_database_count_tracks_sites_manifest():
    deploy_script = DEPLOY_ONE_DB.read_text()
    sites_lib = SITES_LIB.read_text()

    expected_non_manifest_databases = {
        "recipes",
        "assistant",
        "reminders2",
        "reminders",
        "auth2db",
        "authdb",
        "ideal_city",
        "servinga",
        "solfeo",
        "ticket_manager",
        "travelsearch",
    }
    assert expected_non_manifest_databases.issubset(
        set(sites_lib.split("NON_MANIFEST_DATABASES=(")[1].split(")", 1)[0].split())
    )
    assert "sites_with_db | awk 'END { print NR + 0 }'" in sites_lib
    assert "+ ${#NON_MANIFEST_DATABASES[@]}" in sites_lib
    assert "expected_application_database_count" in deploy_script
    assert 'if [ "$database_count" != "$expected_database_count" ]; then' in (
        deploy_script
    )
    assert 'if [ "$database_count" != "24" ]; then' not in deploy_script


def test_target_validation_plan_checks_every_database_and_special_extensions():
    result = run_plan_only(VALIDATE_TARGET, "restore-test")

    assert result.returncode == 0, result.stderr
    assert result.stdout.count("PLAN validate database=") == 24
    assert "PLAN postgis smoke database=ideal_city" in result.stdout
    assert "PLAN vector smoke database=assistant" in result.stdout
    assert "PLAN target database count=27" in result.stdout
    validate_script = VALIDATE_TARGET.read_text()
    assert "target_sequence_value < source_sequence_value" in validate_script
    assert 'database_count" != "$expected_database_count"' in validate_script


def test_recipes_duplicate_category_transform_is_auditable():
    transform = (
        ROOT
        / "postgres-migration"
        / "transforms"
        / "recipes-merge-duplicate-categories.sql"
    ).read_text()

    assert "recipe_categories" in transform
    assert "category_id = 27" in transform
    assert "SET category_id = 13" in transform
    assert "DELETE FROM recipe_categories" in transform
    assert "LOCK TABLE" in transform


def test_cutover_plan_orders_every_guarded_transition():
    result = run_plan_only(CUTOVER, "cutover-test")

    assert result.returncode == 0, result.stderr
    expected_steps = [
        "stop-web-folders-clients",
        "stop-solfeo-clients",
        "verify-zero-source-writes",
        "capture-final-backups",
        "reset-rehearsal-target",
        "restore-and-validate-target",
        "provision-current-manifest-databases",
        "stop-source-databases",
        "preserve-recipes-container",
        "expose-shared-service",
        "start-web-folders-clients",
        "start-solfeo-clients",
        "validate-production-target",
        "await-acceptance",
    ]
    positions = [
        result.stdout.index(f"PLAN cutover step={step}") for step in expected_steps
    ]
    assert positions == sorted(positions)
    assert "PLAN volume deletion forbidden" in result.stdout
    assert "PGPASSWORD" not in result.stdout
    assert "BACKUP_S3_SECRET_KEY=" not in result.stdout


def test_rollback_plan_restores_original_container_names_before_clients():
    result = run_plan_only(ROLLBACK, "cutover-test")

    assert result.returncode == 0, result.stderr
    expected_steps = [
        "stop-web-folders-clients",
        "stop-solfeo-clients",
        "stop-shared-target",
        "remove-shared-target-container",
        "restore-old-container-names",
        "start-source-databases",
        "provision-manifest-databases",
        "start-web-folders-clients",
        "start-solfeo-clients",
        "validate-source-health",
    ]
    positions = [
        result.stdout.index(f"PLAN rollback step={step}") for step in expected_steps
    ]
    assert positions == sorted(positions)
    assert "web-folders-recipes-db-rollback" in result.stdout
    assert "provision-manifest-databases" in result.stdout
    rollback = ROLLBACK.read_text()
    assert "web_compose run --rm --no-deps db-password-sync" in rollback
    password_sync = (ROOT / "scripts" / "sync-app-db-users.sh").read_text()
    assert 'DB_HOST="${DB_HOST:-recipes-db}"' in password_sync
    assert "sites.yaml" in password_sync
    assert "volume" not in result.stdout.lower() or "volume deletion forbidden" in result.stdout


def test_db_password_sync_quotes_credentials_as_psql_variables():
    fixture_dir = ROOT / f".pytest-sync-quoting-{os.getpid()}"
    shutil.rmtree(fixture_dir, ignore_errors=True)
    fixture_dir.mkdir()
    try:
        yq = fixture_dir / "yq"
        yq.write_text(
            "#!/bin/sh\n"
            "printf 'quoted-worker\\tAPP_DB\\tAPP_USER\\tAPP_PASSWORD\\n'\n"
        )
        pg_isready = fixture_dir / "pg_isready"
        pg_isready.write_text("#!/bin/sh\nexit 0\n")
        psql = fixture_dir / "psql"
        psql.write_text(
            "#!/bin/sh\n"
            "printf 'ARG=%s\\n' \"$@\"\n"
            "printf '%s\\n' SQL_BEGIN\n"
            "cat\n"
        )
        for command in (yq, pg_isready, psql):
            command.chmod(0o755)

        environment = os.environ.copy()
        environment["PATH"] = f"{fixture_dir}:{environment['PATH']}"
        environment.update(
            {
                "SITES_YAML": str(ROOT / "sites.yaml"),
                "APP_DB": "db'; DROP DATABASE recipes; --",
                "APP_USER": "user' OR true --",
                "APP_PASSWORD": "pa'ss'; SELECT pg_sleep(10); --",
            }
        )
        result = subprocess.run(
            ["/bin/sh", str(SYNC_APP_DB_USERS)],
            cwd=ROOT,
            env=environment,
            check=False,
            capture_output=True,
            text=True,
        )

        assert result.returncode == 0, result.stderr
        assert "ARG=--set=app_db=db'; DROP DATABASE recipes; --" in result.stdout
        assert "ARG=--set=app_user=user' OR true --" in result.stdout
        assert (
            "ARG=--set=app_password=pa'ss'; SELECT pg_sleep(10); --"
            in result.stdout
        )
        sql = result.stdout.split("SQL_BEGIN\n", 1)[1]
        assert ":'app_db'" in sql
        assert ":'app_user'" in sql
        assert ":'app_password'" in sql
        assert "db'; DROP DATABASE recipes; --" not in sql
        assert "user' OR true --" not in sql
        assert "pa'ss'; SELECT pg_sleep(10); --" not in sql
    finally:
        shutil.rmtree(fixture_dir, ignore_errors=True)


def test_real_cutover_requires_explicit_confirmations_before_docker():
    result = subprocess.run(
        [str(CUTOVER), "unconfirmed"],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )

    assert result.returncode != 0
    assert "confirmation required for stop-web-folders-clients" in result.stderr
    assert "docker stop" not in result.stdout


def test_cutover_scripts_contain_no_volume_deletion_command():
    scripts = (CUTOVER.read_text(), ROLLBACK.read_text())

    cutover, rollback = scripts
    assert "docker volume rm web-folders_shared_postgres_data" in cutover
    assert "docker volume rm" not in rollback
    for source_volume in (
        "web-folders_recipes_postgres_data",
        "web-folders_assistant-db-data",
        "web-folders_reminders2_postgres_data",
        "solfeo-production_postgres_data",
    ):
        assert source_volume not in cutover


def test_cutover_keeps_s3_uploader_alive_until_final_backup_finishes():
    cutover = CUTOVER.read_text()

    assert (
        "admin-routine-backend|admin-routine-frontend" in cutover
        or "admin-routine-backend" in cutover
    )
    assert "web_compose stop admin-routine-backend" in cutover
    assert "compose up -d migration-utility" in cutover
    assert "ensure_utility" in cutover
    assert "web_compose start admin-routine-backend" in cutover
    assert '"$SCRIPT_DIR/inventory.sh" "$timestamp"' in cutover
    assert 'web_compose up -d --no-build "${services[@]}"' in cutover
    assert 'web_compose start "${services[@]}"' not in cutover
    assert (
        "compose run --rm --no-deps -e DB_HOST=postgres-next db-password-sync"
        in cutover
    )


def test_cutover_handles_solfeo_orphan_worker_containers():
    scripts = (CUTOVER.read_text(), ROLLBACK.read_text())

    for script in scripts:
        assert 'com.docker.compose.project=solfeo-production' in script
        assert 'grep -v "^solfeo-production-postgres-1$"' in script
