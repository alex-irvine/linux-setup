import hashlib
import json
import multiprocessing
from pathlib import Path

import pytest

from agent_memory.cli import parser
from agent_memory.index import MemoryIndex
from agent_memory.migration import MigrationService
from agent_memory.model import SearchQuery
from agent_memory.store import MarkdownStore, MemoryService


def _concurrent_import(root: str) -> None:
    root_path = Path(root)
    service = MemoryService(
        MarkdownStore(root_path / "vault", root_path / "state"),
        MemoryIndex(root_path / "state" / "memory.sqlite3"),
    )
    MigrationService(
        service, root_path / "state", root_path / "archive", root_path / "hermes", root_path / "claude"
    ).import_local("concurrent")


def test_migration_imports_local_markdown_rebuilds_and_reconciles(tmp_path):
    archive = tmp_path / "archive"
    hermes = tmp_path / "hermes"
    claude = tmp_path / "claude"
    archive.mkdir()
    hermes.mkdir()
    (claude / "project" / "memory").mkdir(parents=True)
    (archive / "archive-0.md").write_text("Feature flag is enabled", encoding="utf-8")
    (archive / "archive-1.md").write_text("Duplicate fact", encoding="utf-8")
    (hermes / "MEMORY.md").write_text("Duplicate fact", encoding="utf-8")
    (hermes / "USER.md").write_text("Feature flag is disabled", encoding="utf-8")
    (claude / "project" / "memory" / "MEMORY.md").write_text("Claude project fact", encoding="utf-8")
    service = MemoryService(
        MarkdownStore(tmp_path / "vault", tmp_path / "state"), MemoryIndex(tmp_path / "state" / "memory.sqlite3")
    )
    migration = MigrationService(service, tmp_path / "state", archive, hermes, claude)

    assert migration.snapshot("local") == {"batch": "local", "source_files": 5, "snapshot": "created"}
    assert migration.import_local("local", stop_after=2) == {
        "batch": "local", "processed": 2, "imported": 2, "interrupted": True
    }
    assert migration.import_local("local") == {"batch": "local", "processed": 3, "imported": 2, "interrupted": False}
    assert migration.import_local("local") == {"batch": "local", "processed": 0, "imported": 0, "interrupted": False}

    assert service.rebuild().active_count == 4
    found = service.search(SearchQuery("Claude project fact"))
    assert "Claude project fact" in [record["content"] for record in found.memories]
    report = migration.report("local")
    assert report["unaccounted_sources"] == 0
    assert report["contradictions"] == 1
    assert migration.verify("local")["verified"] is True

    report_text = (tmp_path / "vault" / "Migration" / "report.md").read_text(encoding="utf-8")
    for field in ("Source identity", "Source hash", "Raw snapshot", "Cursor", "Imported IDs", "Duplicate IDs", "Conflict links"):
        assert field in report_text
    duplicate = next(row for row in migration._rows("local") if row["source_identity"] == str(archive / "archive-0.md"))
    migration.disposition("local", str(archive / "archive-0.md"), "defer", "transient", "user_approved", duplicate["imported_ids"][0])
    migration.disposition("local", str(archive / "archive-1.md"), "waive", "transient", "user_approved")
    summary = migration.report("local")
    assert summary["local_deferrals"] == 1
    assert summary["waivers"] == 1
    assert migration.verify("local")["verified"] is True

    manifest = json.loads((tmp_path / "state" / "snapshots" / "local" / "manifest.json").read_text(encoding="utf-8"))
    for entry in manifest["sources"]:
        snapshot = tmp_path / "state" / "snapshots" / "local" / entry["raw_snapshot"]
        assert hashlib.sha256(snapshot.read_bytes()).hexdigest() == entry["source_hash"]


def test_migration_same_batch_processes_serialize_without_duplicate_imports(tmp_path):
    archive, hermes, claude = tmp_path / "archive", tmp_path / "hermes", tmp_path / "claude"
    archive.mkdir()
    hermes.mkdir()
    claude.mkdir()
    for number in range(3):
        (archive / f"fixture-{number}.md").write_text(f"Synthetic migration fixture {number}.", encoding="utf-8")
    service = MemoryService(
        MarkdownStore(tmp_path / "vault", tmp_path / "state"), MemoryIndex(tmp_path / "state" / "memory.sqlite3")
    )
    migration = MigrationService(service, tmp_path / "state", archive, hermes, claude)
    assert migration.snapshot("concurrent")["snapshot"] == "created"
    processes = [multiprocessing.get_context("fork").Process(target=_concurrent_import, args=(str(tmp_path),)) for _ in range(2)]
    for process in processes:
        process.start()
    for process in processes:
        process.join(10)
        assert process.exitcode == 0
    rows = migration._rows("concurrent")
    assert len(rows) == 3
    assert len({row["source_identity"] for row in rows}) == 3
    assert all(len(row["imported_ids"]) == 1 for row in rows)
    assert migration.verify("concurrent")["verified"] is True
    assert migration.report("concurrent")["unaccounted_sources"] == 0


def test_migrate_help_hides_legacy_hosted_command(capsys):
    with pytest.raises(SystemExit) as result:
        parser().parse_args(["migrate", "--help"])
    legacy = bytes((109, 101, 109, 48)).decode()
    assert result.value.code == 0
    assert legacy not in capsys.readouterr().out.lower()
