import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "deploy-vps.yml"


def test_workflow_runs_migration_contract_tests_before_deploy():
    workflow = WORKFLOW.read_text()

    assert "python3 -m pytest tests/postgres-migration -q" in workflow
    assert "needs: [validate-config]" in workflow


def test_workflow_builds_and_smokes_shared_postgresql_image():
    workflow = WORKFLOW.read_text()

    assert "docker build --platform linux/amd64" in workflow
    assert "web-folders-postgres:18.7" in workflow
    assert 'CREATE EXTENSION "uuid-ossp"' in workflow
    assert "CREATE EXTENSION postgis" in workflow
    assert "CREATE EXTENSION vector" in workflow
    assert "PostgreSQL 18.7" in workflow


def test_workflow_validates_migration_compose_profile():
    workflow = WORKFLOW.read_text()

    assert "compose.postgres-migration.yaml" in workflow
    assert 'Path("compose.postgres-migration.yaml").read_text()' in workflow
    assert re.search(r'"--profile",\s*"migration"', workflow)
    assert re.search(r'"config",\s*"--quiet"', workflow)


def test_workflow_supplies_telegram_api_placeholders_for_compose_validation():
    workflow = WORKFLOW.read_text()

    assert "FILE_UPLOADER_BOT_TELEGRAM_API_ID" in workflow
    assert "FILE_UPLOADER_BOT_TELEGRAM_API_HASH" in workflow
    assert "FILE_UPLOADER_BOT_POSTGRES_PASSWORD" in workflow
