#!/usr/bin/env python3
import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any


TOP_LEVEL_KEYS = {"version", "target", "sources", "role_authority"}
TARGET_KEYS = {"service", "temporary_service", "volume", "version"}
SOURCE_KEYS = {"id", "container", "admin_role", "admin_database", "databases"}
DATABASE_KEYS = {
    "source_database",
    "target_database",
    "owner",
    "extensions",
    "action",
}
ALLOWED_ACTIONS = {"restore", "archive-only", "system"}
SOURCE_CONTAINERS = {
    "recipes": "web-folders-recipes-db-1",
    "assistant": "web-folders-assistant-db-1",
    "reminders2": "web-folders-reminders2-db-1",
    "solfeo": "solfeo-production-postgres-1",
}
EXPECTED_TARGET = {
    "service": "recipes-db",
    "temporary_service": "postgres-next",
    "volume": "web-folders_shared_postgres_data",
    "version": "18.7",
}
SECRET_KEY_SUFFIXES = ("password", "secret", "token", "credential")
CONNECTION_STRING = re.compile(r"^[a-z][a-z0-9+.-]*://", re.IGNORECASE)


class ManifestError(ValueError):
    pass


def fail(path: str, message: str) -> None:
    raise ManifestError(f"{path}: {message}")


def validate_keys(value: dict[str, Any], expected: set[str], path: str) -> None:
    unknown = set(value) - expected
    if unknown:
        fail(path, f"unknown key(s): {', '.join(sorted(unknown))}")
    missing = expected - set(value)
    if missing:
        fail(path, f"missing key(s): {', '.join(sorted(missing))}")


def reject_secrets(value: Any, path: str = "$") -> None:
    if isinstance(value, dict):
        for key, child in value.items():
            child_path = f"{path}.{key}"
            lowered = key.lower()
            if lowered.endswith(SECRET_KEY_SUFFIXES):
                fail(child_path, "secret field is not allowed in the manifest")
            reject_secrets(child, child_path)
    elif isinstance(value, list):
        for index, child in enumerate(value):
            reject_secrets(child, f"{path}[{index}]")
    elif isinstance(value, str) and CONNECTION_STRING.search(value):
        fail(path, "connection strings are not allowed in the manifest")


def validate_manifest(manifest: Any) -> None:
    if not isinstance(manifest, dict):
        fail("$", "manifest must be a JSON object")
    reject_secrets(manifest)
    validate_keys(manifest, TOP_LEVEL_KEYS, "$")

    if manifest["version"] != 1:
        fail("$.version", "expected version 1")
    if not isinstance(manifest["target"], dict):
        fail("$.target", "expected an object")
    validate_keys(manifest["target"], TARGET_KEYS, "$.target")
    if manifest["target"] != EXPECTED_TARGET:
        fail("$.target", f"expected {EXPECTED_TARGET!r}")

    sources = manifest["sources"]
    if not isinstance(sources, list):
        fail("$.sources", "expected an array")
    if len(sources) != 4:
        fail("$.sources", "expected exactly four source clusters")

    seen_source_ids: set[str] = set()
    restored_targets: dict[str, str] = {}
    archive_databases: list[tuple[str, str, str]] = []
    restored_count = 0

    for source_index, source in enumerate(sources):
        source_path = f"$.sources[{source_index}]"
        if not isinstance(source, dict):
            fail(source_path, "expected an object")
        validate_keys(source, SOURCE_KEYS, source_path)

        source_id = source["id"]
        if source_id in seen_source_ids:
            fail(f"{source_path}.id", f"duplicate source id {source_id!r}")
        seen_source_ids.add(source_id)
        expected_container = SOURCE_CONTAINERS.get(source_id)
        if expected_container is None:
            fail(f"{source_path}.id", f"unexpected source id {source_id!r}")
        if source["container"] != expected_container:
            fail(
                f"{source_path}.container",
                f"expected {expected_container!r} for {source_id!r}",
            )
        if not source["admin_role"] or not source["admin_database"]:
            fail(source_path, "admin_role and admin_database must be non-empty")
        if not isinstance(source["databases"], list):
            fail(f"{source_path}.databases", "expected an array")

        for database_index, database in enumerate(source["databases"]):
            database_path = f"{source_path}.databases[{database_index}]"
            if not isinstance(database, dict):
                fail(database_path, "expected an object")
            validate_keys(database, DATABASE_KEYS, database_path)
            action = database["action"]
            if action not in ALLOWED_ACTIONS:
                fail(
                    f"{database_path}.action",
                    f"unexpected action {action!r}",
                )
            for field in ("source_database", "target_database", "owner"):
                if not isinstance(database[field], str) or not database[field]:
                    fail(f"{database_path}.{field}", "must be a non-empty string")
            if (
                not isinstance(database["extensions"], list)
                or not database["extensions"]
                or not all(
                    isinstance(extension, str) and extension
                    for extension in database["extensions"]
                )
            ):
                fail(f"{database_path}.extensions", "must be a non-empty string array")

            target_database = database["target_database"]
            if action == "restore":
                restored_count += 1
                if target_database == "postgres":
                    fail(
                        f"{database_path}.target_database",
                        "postgres system database cannot be restored",
                    )
                previous = restored_targets.get(target_database)
                if previous is not None:
                    fail(
                        f"{database_path}.target_database",
                        f"duplicate target_database {target_database!r} "
                        f"already used at {previous}",
                    )
                restored_targets[target_database] = database_path
            elif action == "archive-only":
                archive_databases.append(
                    (
                        source["container"],
                        database["source_database"],
                        target_database,
                    )
                )
            elif database["source_database"] != "postgres":
                fail(
                    database_path,
                    "only the postgres maintenance database may use system action",
                )

    if seen_source_ids != set(SOURCE_CONTAINERS):
        fail("$.sources", f"expected source ids {sorted(SOURCE_CONTAINERS)!r}")
    if restored_count != 24:
        fail("$.sources", f"expected 24 restored databases, found {restored_count}")
    expected_archive = [
        (
            "web-folders-recipes-db-1",
            "reminders2",
            "web-folders-recipes-reminders2-legacy",
        )
    ]
    if archive_databases != expected_archive:
        fail("$.sources", f"expected one approved archive-only database: {expected_archive}")

    role_authority = manifest["role_authority"]
    if not isinstance(role_authority, dict):
        fail("$.role_authority", "expected an object")
    expected_role_authority = {
        "reminders2_user": "web-folders-reminders2-db-1"
    }
    if role_authority != expected_role_authority:
        fail(
            "$.role_authority",
            f"expected {expected_role_authority!r}",
        )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()

    try:
        manifest = json.loads(args.manifest.read_text())
        validate_manifest(manifest)
    except (OSError, json.JSONDecodeError, ManifestError) as error:
        print(f"invalid manifest: {error}", file=sys.stderr)
        return 1

    print(f"valid migration manifest: {args.manifest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
