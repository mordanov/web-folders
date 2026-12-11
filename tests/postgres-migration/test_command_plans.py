import os
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
INVENTORY = ROOT / "scripts" / "postgres-migration" / "inventory.sh"
DUMP_ALL = ROOT / "scripts" / "postgres-migration" / "dump-all.sh"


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
    assert result.stdout.count("--sse AES256") == 58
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
