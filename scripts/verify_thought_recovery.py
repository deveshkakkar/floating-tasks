"""Exercise the compiled offline exporter against disposable synthetic backups."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
from uuid import uuid4


def identifier():
    return str(uuid4()).upper()


def files(directory):
    return {p: p.read_bytes() for p in directory.rglob("*") if p.is_file()}


with tempfile.TemporaryDirectory() as root:
    source = Path(root) / "offline copy"
    owner = identifier()
    journal = source / f"thoughts-{owner}.edits"
    journal.mkdir(parents=True)
    legacy = source / f"thoughts-{owner}.json"
    first = dict(id=identifier(), text="Original", capturedAt=1, followUps=[])
    second = dict(id=identifier(), text="New", capturedAt=2, followUps=[])
    detail = dict(id=identifier(), text="Detail", createdAt=3)
    legacy.write_text(json.dumps([first]))
    page = journal / "0.json"
    page.write_text(json.dumps([{"capture": {"_0": second}},
                                {"followUp": {"_0": first["id"], "_1": detail}}]))
    (journal / "page-count").write_text("1")
    (source / f"thoughts-{identifier()}.json").write_text("unrelated")
    original = files(source)
    command = [sys.argv[1], str(source), owner]
    snapshots = []
    for _ in range(2):
        snapshot = Path(subprocess.check_output(command, text=True).strip())
        assert snapshot.parent.parent.samefile(root)
        assert snapshot.parent.stat().st_mode & 0o077 == 0
        assert snapshot.stat().st_mode & 0o077 == 0
        assert snapshot.name == legacy.name and snapshot not in snapshots
        snapshots.append(snapshot)
    for snapshot in snapshots:
        assert json.loads(snapshot.read_text()) == [second, dict(first, followUps=[detail])]
    assert files(source) == original

    page.unlink()
    before = files(Path(root))
    for account in [owner, identifier()]:
        result = subprocess.run(command[:-1] + [account], capture_output=True)
        assert result.returncode != 0 and not result.stdout
        assert files(Path(root)) == before
    print("Verified mixed history, isolated repeat exports, unchanged sources and failure cases.")
