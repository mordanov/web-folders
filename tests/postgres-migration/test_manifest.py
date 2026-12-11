import copy
import json
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MANIFEST_PATH = ROOT / "postgres-migration" / "manifest.json"
VALIDATOR_PATH = ROOT / "postgres-migration" / "validate_manifest.py"


def load_manifest() -> dict:
    assert MANIFEST_PATH.exists(), f"missing migration manifest: {MANIFEST_PATH}"
    return json.loads(MANIFEST_PATH.read_text())


def run_validator(manifest_path: Path) -> subprocess.CompletedProcess[str]:
    assert VALIDATOR_PATH.exists(), f"missing validator: {VALIDATOR_PATH}"
    return subprocess.run(
        [sys.executable, str(VALIDATOR_PATH), str(manifest_path)],
        check=False,
        capture_output=True,
        text=True,
    )


def test_manifest_captures_the_approved_migration_contract():
    manifest = load_manifest()

    assert manifest["target"] == {
        "service": "recipes-db",
        "temporary_service": "postgres-next",
        "volume": "web-folders_shared_postgres_data",
        "version": "18.7",
    }
    assert {
        source["id"] for source in manifest["sources"]
    } == {"recipes", "assistant", "reminders2", "solfeo"}

    databases = [
        database
        for source in manifest["sources"]
        for database in source["databases"]
    ]
    restored = [database for database in databases if database["action"] == "restore"]
    archived = [
        database for database in databases if database["action"] == "archive-only"
    ]

    assert len(restored) == 24
    assert len({database["target_database"] for database in restored}) == 24
    assert all(database["target_database"] != "postgres" for database in restored)
    assert [
        (
            source["container"],
            database["source_database"],
            database["target_database"],
        )
        for source in manifest["sources"]
        for database in source["databases"]
        if database["action"] == "archive-only"
    ] == [
        (
            "web-folders-recipes-db-1",
            "reminders2",
            "web-folders-recipes-reminders2-legacy",
        )
    ]
    assert len(archived) == 1
    assert manifest["role_authority"]["reminders2_user"] == (
        "web-folders-reminders2-db-1"
    )
    assert all(
        database["owner"] and database["extensions"]
        for database in restored
    )


def test_committed_manifest_is_valid(tmp_path):
    result = run_validator(MANIFEST_PATH)

    assert result.returncode == 0, result.stderr
    assert "valid" in result.stdout


def test_validator_rejects_duplicate_target_database(tmp_path):
    manifest = copy.deepcopy(load_manifest())
    restored = [
        database
        for source in manifest["sources"]
        for database in source["databases"]
        if database["action"] == "restore"
    ]
    restored[1]["target_database"] = restored[0]["target_database"]
    invalid_path = tmp_path / "duplicate.json"
    invalid_path.write_text(json.dumps(manifest))

    result = run_validator(invalid_path)

    assert result.returncode != 0
    assert "duplicate target_database" in result.stderr


def test_validator_rejects_secret_fields(tmp_path):
    manifest = copy.deepcopy(load_manifest())
    manifest["password"] = "must-not-be-committed"
    invalid_path = tmp_path / "secret.json"
    invalid_path.write_text(json.dumps(manifest))

    result = run_validator(invalid_path)

    assert result.returncode != 0
    assert "secret field" in result.stderr


def test_validator_rejects_unknown_actions(tmp_path):
    manifest = copy.deepcopy(load_manifest())
    first_database = manifest["sources"][0]["databases"][0]
    first_database["action"] = "merge"
    invalid_path = tmp_path / "action.json"
    invalid_path.write_text(json.dumps(manifest))

    result = run_validator(invalid_path)

    assert result.returncode != 0
    assert "action" in result.stderr
