#!/usr/bin/env python3
import argparse
import json
import os
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any


class RoleStateError(ValueError):
    pass


def quote_identifier(value: str) -> str:
    return '"' + value.replace('"', '""') + '"'


def quote_literal(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def load_manifest(path: Path) -> dict[str, Any]:
    manifest = json.loads(path.read_text())
    sources = manifest.get("sources")
    if not isinstance(sources, list):
        raise RoleStateError("manifest sources must be an array")
    containers = {
        source["container"]
        for source in sources
        if isinstance(source, dict) and isinstance(source.get("container"), str)
    }
    if not containers:
        raise RoleStateError("manifest has no source containers")
    admin_roles = {
        source["admin_role"]
        for source in sources
        if source.get("id") == "recipes"
    }
    if len(admin_roles) != 1:
        raise RoleStateError("manifest recipes source must define one admin role")
    return {
        "containers": containers,
        "role_authority": manifest.get("role_authority", {}),
        "target_superuser": admin_roles.pop(),
    }


def load_role_state(path: Path, expected_containers: set[str]) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    for line_number, raw_line in enumerate(path.read_text().splitlines(), start=1):
        if not raw_line.strip():
            continue
        try:
            record = json.loads(raw_line)
        except json.JSONDecodeError as error:
            raise RoleStateError(
                f"{path.name}:{line_number}: invalid JSON role state"
            ) from error
        if not isinstance(record, dict):
            raise RoleStateError(
                f"{path.name}:{line_number}: role state must be an object"
            )
        source = record.get("source_container")
        role = record.get("role")
        if source not in expected_containers:
            raise RoleStateError(
                f"{path.name}:{line_number}: unexpected source container"
            )
        if not isinstance(role, dict) or not isinstance(role.get("name"), str):
            raise RoleStateError(
                f"{path.name}:{line_number}: role.name must be a string"
            )
        if not isinstance(record.get("memberships", []), list):
            raise RoleStateError(
                f"{path.name}:{line_number}: memberships must be an array"
            )
        if not isinstance(record.get("settings", []), list):
            raise RoleStateError(
                f"{path.name}:{line_number}: settings must be an array"
            )
        records.append(record)
    return records


def role_definition(record: dict[str, Any]) -> str:
    canonical = {
        "role": record["role"],
        "memberships": record["memberships"],
        "settings": record["settings"],
    }
    return json.dumps(canonical, sort_keys=True, separators=(",", ":"))


def select_roles(
    records: list[dict[str, Any]], role_authority: dict[str, str]
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    grouped: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for record in records:
        name = record["role"]["name"]
        if name == "postgres" or name.startswith("pg_"):
            continue
        grouped[name].append(record)

    selected: list[dict[str, Any]] = []
    resolved: list[dict[str, Any]] = []
    unresolved: list[dict[str, Any]] = []

    for role_name in sorted(grouped):
        candidates = grouped[role_name]
        definitions = {role_definition(candidate) for candidate in candidates}
        if len(definitions) == 1:
            selected.append(
                sorted(candidates, key=lambda item: item["source_container"])[0]
            )
            continue

        authority = role_authority.get(role_name)
        matches = [
            candidate
            for candidate in candidates
            if candidate["source_container"] == authority
        ]
        containers = sorted({candidate["source_container"] for candidate in candidates})
        if authority and len(matches) == 1:
            selected.append(matches[0])
            resolved.append(
                {
                    "role": role_name,
                    "source_container": authority,
                    "containers": containers,
                }
            )
        else:
            unresolved.append({"role": role_name, "containers": containers})

    return selected, {"resolved": resolved, "unresolved": unresolved}


def role_attributes(role: dict[str, Any], is_target_superuser: bool) -> list[str]:
    attributes = [
        (
            "SUPERUSER"
            if role.get("is_superuser") and is_target_superuser
            else "NOSUPERUSER"
        ),
        "INHERIT" if role.get("inherit") else "NOINHERIT",
        "CREATEROLE" if role.get("can_create_role") else "NOCREATEROLE",
        "CREATEDB" if role.get("can_create_db") else "NOCREATEDB",
        "LOGIN" if role.get("can_login") else "NOLOGIN",
        "REPLICATION" if role.get("replication") else "NOREPLICATION",
        (
            "BYPASSRLS"
            if role.get("bypass_row_level_security")
            else "NOBYPASSRLS"
        ),
        f"CONNECTION LIMIT {int(role.get('connection_limit', -1))}",
    ]
    if role.get("valid_until") is not None:
        attributes.append(f"VALID UNTIL {quote_literal(str(role['valid_until']))}")
    if role.get("password_verifier") is not None:
        attributes.append(
            f"PASSWORD {quote_literal(str(role['password_verifier']))}"
        )
    return attributes


def render_globals(
    records: list[dict[str, Any]], target_superuser: str
) -> str:
    statements = [
        "\\set ON_ERROR_STOP on",
        "",
    ]
    grants: list[str] = []
    for record in records:
        role = record["role"]
        name = quote_identifier(role["name"])
        statements.extend(
            [
                "DO $migration$",
                "BEGIN",
                f"  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {quote_literal(role['name'])}) THEN",
                f"    CREATE ROLE {name};",
                "  END IF;",
                "END",
                "$migration$;",
                f"ALTER ROLE {name} WITH "
                f"{' '.join(role_attributes(role, role['name'] == target_superuser))};",
                "",
            ]
        )
        for membership in record["memberships"]:
            parent = quote_identifier(str(membership["role"]))
            grant = f"GRANT {parent} TO {name}"
            if membership.get("admin_option"):
                grant += " WITH ADMIN OPTION"
            grants.append(grant + ";")
    if grants:
        statements.extend(["-- Role memberships", *grants, ""])
    return "\n".join(statements)


def render_settings(records: list[dict[str, Any]]) -> str:
    statements = ["\\set ON_ERROR_STOP on", ""]
    for record in records:
        role_name = quote_identifier(record["role"]["name"])
        for setting in record["settings"]:
            database = setting.get("database")
            configuration = setting.get("configuration") or []
            if not isinstance(database, str) or not database:
                raise RoleStateError("role setting has no database")
            if not isinstance(configuration, list):
                raise RoleStateError("role setting configuration must be an array")
            for item in configuration:
                if not isinstance(item, str) or "=" not in item:
                    raise RoleStateError("role setting must contain key=value")
                key, value = item.split("=", 1)
                if not key.replace("_", "").isalnum():
                    raise RoleStateError("role setting key is invalid")
                statements.append(
                    f"ALTER ROLE {role_name} IN DATABASE "
                    f"{quote_identifier(database)} SET {key} TO "
                    f"{quote_literal(value)};"
                )
    statements.append("")
    return "\n".join(statements)


def write_private(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    os.chmod(path, 0o600)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--role-state", type=Path, action="append", required=True)
    parser.add_argument("--output-globals", type=Path, required=True)
    parser.add_argument("--output-settings", type=Path, required=True)
    parser.add_argument("--collision-report", type=Path, required=True)
    args = parser.parse_args()

    for output in (
        args.output_globals,
        args.output_settings,
    ):
        output.unlink(missing_ok=True)
    try:
        manifest = load_manifest(args.manifest)
        records = [
            record
            for state_path in args.role_state
            for record in load_role_state(state_path, manifest["containers"])
        ]
        selected, report = select_roles(records, manifest["role_authority"])
        write_private(args.collision_report, json.dumps(report, indent=2) + "\n")
        if report["unresolved"]:
            unresolved = ", ".join(item["role"] for item in report["unresolved"])
            raise RoleStateError(f"unresolved role collision: {unresolved}")
        write_private(
            args.output_globals,
            render_globals(selected, manifest["target_superuser"]),
        )
        write_private(args.output_settings, render_settings(selected))
    except (OSError, json.JSONDecodeError, RoleStateError) as error:
        print(f"role merge failed: {error}", file=sys.stderr)
        return 1

    print(
        f"merged {len(selected)} roles into "
        f"{args.output_globals} and {args.output_settings}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
