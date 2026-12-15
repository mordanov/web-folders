import json
import os
import re
import shutil
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
COMPOSE_FILE = ROOT / "docker-compose.yaml"


def compose_command() -> list[str]:
    if shutil.which("docker-compose"):
        return ["docker-compose"]
    docker = shutil.which("docker")
    if docker:
        probe = subprocess.run(
            [docker, "compose", "version"],
            check=False,
            capture_output=True,
        )
        if probe.returncode == 0:
            return [docker, "compose"]
    raise AssertionError("Docker Compose is required for topology tests")


def render_compose(*extra_files: str) -> dict:
    environment = os.environ.copy()
    compose_text = COMPOSE_FILE.read_text()
    for extra_file in extra_files:
        compose_text += "\n" + (ROOT / extra_file).read_text()
    for name in re.findall(
        r"\$\{([A-Z0-9_]+):\?", compose_text
    ):
        environment.setdefault(name, "test-only")
    environment.setdefault(
        "ASSISTANT_IMAGE",
        "ghcr.io/mordanov/miveralta-assistant-backend:placeholder",
    )
    result = subprocess.run(
        [
            *compose_command(),
            "-f",
            str(COMPOSE_FILE),
            *sum((["-f", str(ROOT / file)] for file in extra_files), []),
            *(["--profile", "migration"] if extra_files else []),
            "config",
            "--format",
            "json",
        ],
        cwd=ROOT,
        env=environment,
        check=True,
        capture_output=True,
        text=True,
    )
    return json.loads(result.stdout)


def test_compose_exposes_exactly_one_postgresql_server():
    config = render_compose()
    services = config["services"]

    assert "recipes-db" in services
    assert "assistant-db" not in services
    assert "reminders2-db" not in services
    assert services["recipes-db"]["image"].startswith("web-folders-postgres:")


def test_shared_service_preserves_remaining_database_hostnames():
    config = render_compose()
    recipes_db = config["services"]["recipes-db"]
    networks = recipes_db["networks"]

    assert networks["default"]["aliases"] == [
        "assistant-db",
        "recipes-db",
    ] or set(networks["default"]["aliases"]) == {
        "assistant-db",
        "recipes-db",
    }
    assert networks["solfeo_database"]["aliases"] == ["postgres"]
    assert recipes_db.get("ports") is None


def test_application_dependencies_and_storage_use_only_shared_database():
    config = render_compose()
    services = config["services"]

    for service in (
        "assistant-migrate",
        "reminders2-backend",
        "db-password-sync",
    ):
        assert "recipes-db" in services[service]["depends_on"]

    reminders_database_url = services["reminders2-backend"]["environment"][
        "DATABASE_URL"
    ]
    assert "@recipes-db:5432/" in reminders_database_url
    assert "reminders2-db" not in reminders_database_url

    volumes = config["volumes"]
    assert "shared_postgres_data" in volumes
    assert "recipes_postgres_data" not in volumes
    assert "assistant-db-data" not in volumes
    assert "reminders2_postgres_data" not in volumes

    mounts = services["recipes-db"]["volumes"]
    assert any(
        mount["source"] == "shared_postgres_data"
        and mount["target"] == "/var/lib/postgresql"
        for mount in mounts
    )


def test_file_uploader_bot_uses_shared_database_topology():
    services = render_compose()["services"]
    uploader = services["file-uploader-bot"]

    database_url = uploader["environment"]["DATABASE_URL"]
    assert database_url.startswith(
        "postgresql+asyncpg://file_uploader_bot_user:"
    )
    assert "@recipes-db:5432/file_uploader_bot" in database_url
    assert "recipes-db" in uploader["depends_on"]
    assert "db-password-sync" in uploader["depends_on"]

    required_database_environment = {
        "FILE_UPLOADER_BOT_POSTGRES_DB",
        "FILE_UPLOADER_BOT_POSTGRES_USER",
        "FILE_UPLOADER_BOT_POSTGRES_PASSWORD",
    }
    for service in ("recipes-db", "db-password-sync"):
        assert required_database_environment.issubset(
            services[service]["environment"]
        )

    compose_text = COMPOSE_FILE.read_text()
    required_password = (
        "${FILE_UPLOADER_BOT_POSTGRES_PASSWORD:"
        "?FILE_UPLOADER_BOT_POSTGRES_PASSWORD is required}"
    )
    assert compose_text.count(required_password) == 3
    assert (
        "${FILE_UPLOADER_BOT_POSTGRES_PASSWORD:"
        "-change-me-file-uploader-bot-db}"
        not in compose_text
    )


def test_file_uploader_bot_receives_gmail_deployment_environment():
    uploader = render_compose()["services"]["file-uploader-bot"]["environment"]

    runtime_names = {
        "GMAIL_ENABLED",
        "GMAIL_ACCOUNTS",
        "GMAIL_CLIENT_ID",
        "GMAIL_CLIENT_SECRET",
        "GMAIL_VERA_EMAIL",
        "GMAIL_VERA_REFRESH_TOKEN",
        "GMAIL_TAISIA_EMAIL",
        "GMAIL_TAISIA_REFRESH_TOKEN",
        "GMAIL_POLL_INTERVAL_SECONDS",
        "GMAIL_NOTIFICATION_CHAT_ID",
        "GMAIL_MCP_ENABLED",
        "GMAIL_MCP_SERVER_URL",
        "EMAIL_SOURCE_LANGUAGE",
        "OPENAI_MODEL",
    }
    missing_runtime_names = runtime_names - uploader.keys()
    assert not missing_runtime_names


def test_sites_manifest_does_not_deploy_removed_database_services():
    sites = (ROOT / "sites.yaml").read_text()

    assert "assistant-db" not in sites
    assert "reminders2-db" not in sites


def test_solfeo_database_network_is_external_and_configurable():
    network = render_compose()["networks"]["solfeo_database"]

    assert network["external"] is True
    assert network["name"].endswith("database")


def test_rehearsal_target_uses_postgresql_18_parent_mount():
    config = render_compose("compose.postgres-migration.yaml")

    mounts = config["services"]["postgres-next"]["volumes"]
    assert any(
        mount["source"] == "shared_postgres_data"
        and mount["target"] == "/var/lib/postgresql"
        for mount in mounts
    )
