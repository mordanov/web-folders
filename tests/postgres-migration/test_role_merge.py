import json
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MERGER_PATH = ROOT / "postgres-migration" / "merge-role-state.py"
EXPORT_SQL_PATH = ROOT / "postgres-migration" / "export-role-state.sql"
MANIFEST_PATH = ROOT / "postgres-migration" / "manifest.json"


def role_record(
    source: str,
    name: str,
    verifier: str | None = None,
    *,
    memberships: list[dict] | None = None,
    settings: list[dict] | None = None,
) -> dict:
    return {
        "source_container": source,
        "role": {
            "name": name,
            "password_verifier": verifier,
            "is_superuser": False,
            "inherit": True,
            "can_create_role": False,
            "can_create_db": False,
            "can_login": True,
            "replication": False,
            "bypass_row_level_security": False,
            "connection_limit": -1,
            "valid_until": None,
        },
        "memberships": memberships or [],
        "settings": settings or [],
    }


def write_jsonl(path: Path, records: list[dict]) -> Path:
    path.write_text("".join(json.dumps(record) + "\n" for record in records))
    return path


def run_merge(
    tmp_path: Path, state_paths: list[Path]
) -> tuple[subprocess.CompletedProcess[str], Path, Path, Path]:
    globals_path = tmp_path / "globals.sql"
    settings_path = tmp_path / "settings.sql"
    report_path = tmp_path / "collisions.json"
    command = [
        sys.executable,
        str(MERGER_PATH),
        "--manifest",
        str(MANIFEST_PATH),
        *sum((["--role-state", str(path)] for path in state_paths), []),
        "--output-globals",
        str(globals_path),
        "--output-settings",
        str(settings_path),
        "--collision-report",
        str(report_path),
    ]
    result = subprocess.run(command, check=False, capture_output=True, text=True)
    return result, globals_path, settings_path, report_path


def test_export_query_covers_roles_memberships_and_settings_without_printing():
    assert EXPORT_SQL_PATH.exists(), f"missing exporter: {EXPORT_SQL_PATH}"
    sql = EXPORT_SQL_PATH.read_text()

    for relation in ("pg_authid", "pg_auth_members", "pg_db_role_setting"):
        assert relation in sql
    assert "rolpassword" in sql
    assert "password_verifier" in sql
    assert "COPY" in sql
    assert "\\echo" not in sql
    assert sql.index("\\set QUIET on") < sql.index("\\pset tuples_only on")
    assert sql.index("\\set QUIET on") < sql.index("\\pset format unaligned")


def test_merge_uses_explicit_authority_and_never_logs_verifiers(tmp_path):
    stale_state = write_jsonl(
        tmp_path / "recipes.jsonl",
        [
            role_record(
                "web-folders-recipes-db-1",
                "reminders2_user",
                "SCRAM-SHA-256$stale",
            )
        ],
    )
    active_state = write_jsonl(
        tmp_path / "reminders2.jsonl",
        [
            role_record(
                "web-folders-reminders2-db-1",
                "reminders2_user",
                "SCRAM-SHA-256$active",
            )
        ],
    )

    result, globals_path, _, report_path = run_merge(
        tmp_path, [stale_state, active_state]
    )

    assert result.returncode == 0, result.stderr
    assert globals_path.read_text().count('"reminders2_user"') >= 1
    assert "SCRAM-SHA-256$active" in globals_path.read_text()
    assert "SCRAM-SHA-256$stale" not in globals_path.read_text()
    assert "SCRAM-SHA-256$" not in result.stdout + result.stderr
    report = json.loads(report_path.read_text())
    assert report == {
        "resolved": [
            {
                "role": "reminders2_user",
                "source_container": "web-folders-reminders2-db-1",
                "containers": [
                    "web-folders-recipes-db-1",
                    "web-folders-reminders2-db-1",
                ],
            }
        ],
        "unresolved": [],
    }


def test_merge_rejects_unresolved_role_collision_without_writing_outputs(tmp_path):
    first = write_jsonl(
        tmp_path / "first.jsonl",
        [role_record("web-folders-recipes-db-1", "shared_role", "hash-one")],
    )
    second = write_jsonl(
        tmp_path / "second.jsonl",
        [role_record("web-folders-assistant-db-1", "shared_role", "hash-two")],
    )

    result, globals_path, settings_path, report_path = run_merge(
        tmp_path, [first, second]
    )

    assert result.returncode != 0
    assert "unresolved role collision: shared_role" in result.stderr
    assert "hash-one" not in result.stdout + result.stderr
    assert "hash-two" not in result.stdout + result.stderr
    assert not globals_path.exists()
    assert not settings_path.exists()
    assert json.loads(report_path.read_text()) == {
        "resolved": [],
        "unresolved": [
            {
                "role": "shared_role",
                "containers": [
                    "web-folders-assistant-db-1",
                    "web-folders-recipes-db-1",
                ],
            }
        ],
    }


def test_merge_preserves_memberships_and_database_settings(tmp_path):
    state = write_jsonl(
        tmp_path / "source.jsonl",
        [
            role_record("web-folders-recipes-db-1", "app_group"),
            role_record(
                "web-folders-recipes-db-1",
                "app_user",
                "SCRAM-SHA-256$app",
                memberships=[{"role": "app_group", "admin_option": True}],
                settings=[
                    {
                        "database": "recipes",
                        "configuration": [
                            "search_path=app, public",
                            "statement_timeout=15s",
                        ],
                    }
                ],
            ),
        ],
    )

    result, globals_path, settings_path, _ = run_merge(tmp_path, [state])

    assert result.returncode == 0, result.stderr
    assert 'GRANT "app_group" TO "app_user" WITH ADMIN OPTION;' in (
        globals_path.read_text()
    )
    settings_sql = settings_path.read_text()
    assert 'ALTER ROLE "app_user" IN DATABASE "recipes"' in settings_sql
    assert "SET search_path TO 'app, public';" in settings_sql
    assert "SET statement_timeout TO '15s';" in settings_sql


def test_merge_rejects_source_postgres_role(tmp_path):
    state = write_jsonl(
        tmp_path / "solfeo.jsonl",
        [role_record("solfeo-production-postgres-1", "postgres", "hash")],
    )

    result, _, _, _ = run_merge(tmp_path, [state])

    assert result.returncode == 0, result.stderr
    assert '"postgres"' not in (tmp_path / "globals.sql").read_text()


def test_merge_normalizes_application_roles_to_non_superuser(tmp_path):
    assistant_role = role_record(
        "web-folders-assistant-db-1",
        "assistant",
        "SCRAM-SHA-256$assistant",
    )
    assistant_role["role"]["is_superuser"] = True
    admin_role = role_record(
        "web-folders-recipes-db-1",
        "recipes_user",
        "SCRAM-SHA-256$recipes",
    )
    admin_role["role"]["is_superuser"] = True
    state = write_jsonl(
        tmp_path / "roles.jsonl",
        [assistant_role, admin_role],
    )

    result, globals_path, _, _ = run_merge(tmp_path, [state])

    assert result.returncode == 0, result.stderr
    globals_sql = globals_path.read_text()
    assistant_line = next(
        line for line in globals_sql.splitlines() if 'ALTER ROLE "assistant"' in line
    )
    admin_line = next(
        line for line in globals_sql.splitlines() if 'ALTER ROLE "recipes_user"' in line
    )
    assert "NOSUPERUSER" in assistant_line
    assert "SUPERUSER" in admin_line
