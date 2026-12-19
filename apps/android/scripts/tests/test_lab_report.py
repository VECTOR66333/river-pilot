"""Exercise the offline Lab report through its public CLI."""

import base64
import csv
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "lab-report.py"
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)


def frame(scene, mode="light", **settings):
    return {
        "id": scene,
        "name": scene.title(),
        "group": "Conversation",
        "preset": "reference",
        "mode": mode,
        "palette": "default",
        "width": 402,
        "height": 874,
        "fontScale": 1,
        "locale": "en-US",
        "renderer": "robolectric",
        "file": f"{scene}-{mode}.png",
    } | settings


class ReportTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.out = self.root / "report"

    def capture(self, name, *frames):
        folder = self.root / name
        folder.mkdir()
        (folder / "manifest.json").write_text(
            json.dumps({"revision": name, "renders": frames})
        )
        for f in frames:
            (folder / f["file"]).write_bytes(PNG)
        return folder

    def generate(self, *args, success=True):
        result = subprocess.run(
            [sys.executable, SCRIPT, *args, "--output", self.out],
            capture_output=True,
            text=True,
            check=False,
        )
        assert (result.returncode == 0) == success, result.stderr
        if not success:
            return result.stderr
        html = (self.out / "index.html").read_text()
        data = json.loads(html.split('id="data">', 1)[1].split("</script>", 1)[0])
        for pairs in data.values():
            for pair in pairs:
                for f in pair:
                    if f and f["src"]:
                        assert (self.out / f["src"]).is_file()
        return data

    def test_revision_pairs_change_and_missing_appearances(self):
        before = self.capture(
            "a", frame("chat"), frame("row"), frame("code", fontScale=1.5)
        )
        after = self.capture(
            "b", frame("row"), frame("chat"), frame("chat", "dark"), frame("code")
        )
        changed = after / "chat-light.png"
        changed.write_bytes(PNG + b"edited")
        data = self.generate(after, "--before", before)
        assert data == self.generate(after, "--before", before)
        pairs = data["Before / after"]
        assert len(pairs) == 5
        assert pairs[0][0]["src"] == pairs[0][1]["src"]
        assert pairs[1][0]["src"] != pairs[1][1]["src"]
        assert (before / "chat-light.png").read_bytes() == PNG
        assert pairs[2][0] is None
        assert pairs[3][0] is None
        assert pairs[4][1] is None
        light, dark = data["Light / dark"][1]
        assert [light["mode"], dark["mode"]] == ["light", "dark"]

    def test_ios_mapping_includes_different_ids_and_unpaired_rows(self):
        android = self.capture(
            "current", frame("work"), frame("offline"), frame("other")
        )
        ios = self.root / "ios"
        ios.mkdir()
        with (ios / "comparison.csv").open(
            "w", newline="", encoding="utf-8-sig"
        ) as handle:
            writer = csv.writer(handle)
            writer.writerow(
                ["Android", "iOS", "Mode", "Coverage", "Group", "Screen", "Note"]
            )
            for scene, stem, relation in [
                ("work.png", "work-details", "Related steps"),
                ("work.png", "work-expanded", "Side by side"),
                ("offline.png", "recovery", "Side by side"),
                ("", "other", "iOS only"),
            ]:
                (ios / f"{stem}.png").write_bytes(PNG)
                writer.writerow(
                    [
                        scene,
                        f"{stem}.png",
                        "Light",
                        relation,
                        "Review",
                        stem,
                        "</script>",
                    ]
                )
        pairs = self.generate(android, "--ios", ios)["iOS / Android"]
        assert pairs[0][0]["relationship"] == "Related steps"
        assert [(ios["file"], android["id"]) for ios, android in pairs[:2]] == [
            ("work-details.png", "work"),
            ("work-expanded.png", "work"),
        ]
        assert pairs[2][0]["file"] == "recovery.png"
        assert pairs[3][0] is None
        assert pairs[4][1] is None

    def test_rejects_ambiguous_or_broken_captures(self):
        duplicate = self.capture("bad", frame("chat"), frame("chat"))
        assert "Duplicate" in self.generate(duplicate, success=False)
        missing = self.capture("missing", frame("chat"))
        (missing / "chat-light.png").unlink()
        self.generate(missing, success=False)
        assert (self.out / "index.html").is_file()
        self.generate(
            self.capture("outside", frame("chat", file="../other.png")), success=False
        )
