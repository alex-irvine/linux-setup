from __future__ import annotations

import hashlib
import json
import os
import tempfile
import fcntl
from contextlib import contextmanager
from functools import wraps
from pathlib import Path
from uuid import UUID

from .model import AddRequest, MemoryError
from .store import MemoryService


def batch_locked(method):
    @wraps(method)
    def wrapped(self, batch, *args, **kwargs):
        with self._locked(batch):
            return method(self, batch, *args, **kwargs)
    return wrapped


class MigrationService:
    """Imports immutable source snapshots while retaining an append-only audit ledger."""

    def __init__(self, service: MemoryService, home: Path, archive: Path | None = None,
                 hermes: Path | None = None, claude: Path | None = None) -> None:
        self.service = service
        self.home = home
        root = service.store.vault.parents[2] if len(service.store.vault.parents) >= 3 else Path.home() / "dotfiles"
        self.archive = archive or root / "docs/cross-provider-memory/archive-2026-07-22"
        self.hermes = hermes or Path.home() / ".hermes/memories"
        self.claude = claude or Path.home() / ".claude/projects"

    def _batch_dir(self, batch: str) -> Path:
        if not batch or "/" in batch or ".." in batch:
            raise MemoryError("invalid_request", "batch must be a simple identifier")
        return self.home / "snapshots" / batch

    @contextmanager
    def _locked(self, batch: str):
        lock_path = self._batch_dir(batch).with_suffix(".lock")
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        with lock_path.open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)

    def _manifest_path(self, batch: str) -> Path:
        return self._batch_dir(batch) / "manifest.json"

    def _ledger_path(self, batch: str) -> Path:
        return self._batch_dir(batch) / "ledger.jsonl"

    def _sources(self) -> list[tuple[str, Path]]:
        sources = [("archive", path) for path in sorted(self.archive.glob("*.md"))]
        sources.extend(("hermes", self.hermes / name) for name in ("MEMORY.md", "USER.md")
                       if (self.hermes / name).is_file())
        sources.extend(("claude", path) for path in sorted(self.claude.glob("**/memory/*.md")))
        return sources

    @staticmethod
    def _hash(raw: bytes) -> str:
        return hashlib.sha256(raw).hexdigest()

    @batch_locked
    def snapshot(self, batch: str) -> dict:
        directory = self._batch_dir(batch)
        manifest_path = self._manifest_path(batch)
        if manifest_path.exists():
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            return {"batch": batch, "source_files": len(manifest["sources"]), "snapshot": "existing"}
        raw_directory = directory / "raw"
        raw_directory.mkdir(parents=True, exist_ok=False)
        entries = []
        for number, (kind, path) in enumerate(self._sources()):
            # Read bytes once before parsing; every import works only from this copy.
            raw = path.read_bytes()
            relative = f"raw/{number:04d}.bin"
            destination = directory / relative
            destination.write_bytes(raw)
            entries.append({"source_kind": kind, "source_identity": str(path),
                            "source_hash": self._hash(raw), "raw_snapshot": relative})
        manifest = {"batch": batch, "sources": entries}
        self._write_json_new(manifest_path, manifest)
        return {"batch": batch, "source_files": len(entries), "snapshot": "created"}

    @staticmethod
    def _write_json_new(path: Path, value: dict) -> None:
        descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as file:
                json.dump(value, file, sort_keys=True, separators=(",", ":"))
                file.flush()
                os.fsync(file.fileno())
            os.link(temporary, path)
        except FileExistsError:
            raise MemoryError("snapshot_exists", f"immutable snapshot already exists: {path}")
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)

    def _manifest(self, batch: str) -> dict:
        path = self._manifest_path(batch)
        if not path.exists():
            raise MemoryError("not_found", "migration snapshot does not exist")
        return json.loads(path.read_text(encoding="utf-8"))

    def _rows(self, batch: str) -> list[dict]:
        path = self._ledger_path(batch)
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]

    def _append(self, batch: str, row: dict) -> None:
        path = self._ledger_path(batch)
        path.parent.mkdir(parents=True, exist_ok=True)
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.write(descriptor, (json.dumps(row, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8"))
            os.fsync(descriptor)
        finally:
            os.close(descriptor)

    @staticmethod
    def _row(entry: dict, **values) -> dict:
        return {"source_kind": entry["source_kind"], "source_identity": entry["source_identity"],
                "source_hash": entry["source_hash"], "cursor": None, "raw_snapshot": entry["raw_snapshot"], "raw_count": 1,
                "imported_ids": [], "duplicates": [], "conflicts": [], "failures": [],
                "deferred": None, "waiver": None, **values}

    def _latest(self, batch: str) -> dict[str, dict]:
        latest = {}
        for row in self._rows(batch):
            latest[row["source_identity"]] = row
        return latest

    @staticmethod
    def _contradiction_key(text: str) -> str | None:
        normalized = " ".join(text.lower().split())
        if " enabled" in normalized or " disabled" in normalized:
            return hashlib.sha256(normalized.replace(" enabled", "").replace(" disabled", "").encode("utf-8")).hexdigest()
        return None

    @batch_locked
    def disposition(self, batch: str, source_identity: str, action: str, reason: str,
                    decision: str, note_id: str | None = None) -> dict:
        """Append a user-approved exclusion or waiver without changing snapshots."""
        entries = {entry["source_identity"]: entry for entry in self._manifest(batch)["sources"]}
        entry = entries.get(source_identity)
        if entry is None or action not in {"defer", "waive"}:
            raise MemoryError("invalid_request", "unknown migration source or disposition")
        latest = self._latest(batch).get(source_identity)
        if latest is None:
            raise MemoryError("invalid_request", "source has no prior migration accounting")
        if action == "defer":
            if note_id is None or latest.get("imported_ids") != [note_id]:
                raise MemoryError("invalid_request", "note id does not match the imported source")
            path = self.service.store._path(UUID(note_id))
            if not path.exists():
                raise MemoryError("not_found", "generated note does not exist")
            path.unlink()
            row = self._row(entry, deferred={"status": "deferred", "reason": reason, "decision": decision})
        else:
            row = self._row(entry, imported_ids=latest.get("imported_ids", []),
                            duplicates=latest.get("duplicates", []),
                            waiver={"status": "waived", "reason": reason, "decision": decision})
        self._append(batch, row)
        return {"batch": batch, "source_identity": source_identity, "action": action, "reason": reason}

    @batch_locked
    def import_local(self, batch: str, stop_after: int | None = None) -> dict:
        manifest = self._manifest(batch)
        latest = self._latest(batch)
        all_rows = self._rows(batch)
        hashes = {row["source_hash"]: row for row in all_rows if row.get("imported_ids")}
        contradictions = {row.get("contradiction_key"): row for row in all_rows if row.get("contradiction_key")}
        processed = imported = 0
        for entry in manifest["sources"]:
            if entry["source_identity"] in latest:
                continue
            if stop_after is not None and processed >= stop_after:
                return {"batch": batch, "processed": processed, "imported": imported, "interrupted": True}
            processed += 1
            duplicate = hashes.get(entry["source_hash"])
            if duplicate:
                row = self._row(entry, duplicates=duplicate["imported_ids"])
                self._append(batch, row)
                continue
            raw = (self._batch_dir(batch) / entry["raw_snapshot"]).read_bytes()
            try:
                text = raw.decode("utf-8")
                key = self._contradiction_key(text)
                conflict = contradictions.get(key) if key else None
                request_id = f"migration:{batch}:{entry['source_hash']}:{self._hash(entry['source_identity'].encode())}"
                record = self.service.add(AddRequest(request_id, "fact", "global", text,
                                                        tags=("migration", batch, entry["source_kind"])))
                row = self._row(entry, imported_ids=[str(record.id)],
                                conflicts=[f"review:{conflict['source_identity']}"] if conflict else [],
                                contradiction_key=key)
                self._append(batch, row)
                hashes[entry["source_hash"]] = row
                if key:
                    contradictions[key] = row
                imported += 1
            except (UnicodeDecodeError, OSError, MemoryError) as error:
                self._append(batch, self._row(entry, failures=[type(error).__name__]))
        return {"batch": batch, "processed": processed, "imported": imported, "interrupted": False}

    def _summary(self, batch: str) -> dict:
        manifest = self._manifest(batch)
        rows = self._rows(batch)
        latest = self._latest(batch)
        unaccounted = [entry for entry in manifest["sources"] if entry["source_identity"] not in latest or not any(
            latest[entry["source_identity"]].get(key) for key in ("imported_ids", "duplicates", "deferred", "waiver"))]
        conflicts = sum(len(row.get("conflicts", [])) for row in latest.values())
        return {"batch": batch, "source_files": len(manifest["sources"]), "ledger_rows": len(rows),
                "unaccounted_sources": len(unaccounted), "contradictions": conflicts,
                "local_deferrals": sum(bool(row.get("deferred")) for row in latest.values()),
                "waivers": sum(bool(row.get("waiver")) for row in latest.values()),
                "manifest_hash": self._hash(self._manifest_path(batch).read_bytes())}

    @batch_locked
    def report(self, batch: str) -> dict:
        summary = self._summary(batch)
        rows = self._rows(batch)
        destination = self.service.store.vault / "Migration" / "report.md"
        destination.parent.mkdir(parents=True, exist_ok=True)
        lines = ["# Migration Reconciliation Report", "", f"Batch: `{batch}`", "",
                 f"Manifest SHA-256: `{summary['manifest_hash']}`", "",
                 "| Source kind | Source identity | Source hash | Raw snapshot | Raw count | Cursor | Imported IDs | Duplicate IDs | Conflict links | Failures | Deferrals | Waiver reason | Waiver decision |",
                 "| --- | --- | --- | --- | ---: | --- | --- | --- | --- | --- | --- | --- | --- |"]
        for row in rows:
            lines.append("| {source_kind} | {source_identity} | {source_hash} | {raw_snapshot} | {raw_count} | {cursor} | {imported} | {duplicates} | {conflicts} | {failures} | {deferred} | {waiver_reason} | {waiver_decision} |".format(
                source_kind=row["source_kind"], source_identity=row["source_identity"], source_hash=row.get("source_hash") or "-",
                raw_snapshot=row.get("raw_snapshot") or "-", raw_count=row.get("raw_count", 1), cursor=row.get("cursor") or "-",
                imported=",".join(row["imported_ids"]) or "-", duplicates=",".join(row["duplicates"]) or "-",
                conflicts=",".join(row["conflicts"]) or "-", deferred=row["deferred"]["reason"] if row["deferred"] else "-",
                failures=",".join(row["failures"]) or "-", waiver_reason=row["waiver"]["reason"] if row["waiver"] else "-",
                waiver_decision=row["waiver"]["decision"] if row["waiver"] else "-"))
        lines.extend(["", f"Source files: {summary['source_files']}", f"Unaccounted sources: {summary['unaccounted_sources']}",
                      f"Contradictions requiring review: {summary['contradictions']}"])
        destination.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return summary

    @batch_locked
    def verify(self, batch: str) -> dict:
        summary = self._summary(batch)
        for entry in self._manifest(batch)["sources"]:
            snapshot = self._batch_dir(batch) / entry["raw_snapshot"]
            if not snapshot.is_file() or self._hash(snapshot.read_bytes()) != entry["source_hash"]:
                raise MemoryError("verification_failed", "snapshot hash mismatch")
        if summary["unaccounted_sources"]:
            raise MemoryError("verification_failed", "migration has unaccounted sources")
        return {**summary, "verified": True}
