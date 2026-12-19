#!/usr/bin/env python3
"""Build an offline contact sheet from Android UI Lab captures. No packages required."""

import argparse
import csv
import hashlib
import json
import sys
from pathlib import Path

# Never pair two revisions just because the scene name matches.
SETTINGS = (
    "id",
    "preset",
    "mode",
    "palette",
    "width",
    "height",
    "fontScale",
    "locale",
    "renderer",
)
OPTIONAL = ("rtl", "appTextSize", "longText", "density")


def image(root, name, assets):
    source = (root / name).resolve()
    if not source.is_relative_to(root.resolve()) or source.suffix.lower() != ".png":
        msg = f"Expected a PNG inside {root}: {name}"
        raise ValueError(msg)
    if not source.is_file():
        return None
    data = source.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        msg = f"Not a PNG: {name}"
        raise ValueError(msg)
    filename = hashlib.sha256(data).hexdigest() + ".png"
    target = assets / filename
    if not target.exists():
        target.write_bytes(data)
    return f"images/{filename}"


def captures(root, assets):
    manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
    result = {}
    for entry in manifest["renders"]:
        key = tuple(entry[k] for k in SETTINGS) + tuple(entry.get(k) for k in OPTIONAL)
        if key in result:
            msg = f"Duplicate capture: {key}"
            raise ValueError(msg)
        result[key] = {
            **entry,
            "revision": manifest["revision"],
            "src": image(root, entry["file"], assets),
        }
    if not result:
        msg = f"No captures in {root}"
        raise ValueError(msg)
    return result


def ios_frames(root, assets):
    # Explicit mappings win: the same stem can describe different actions on each OS.
    index = root / "comparison.csv"
    if index.exists():
        with index.open(encoding="utf-8-sig", newline="") as handle:
            for row in csv.DictReader(handle):
                if row["iOS"]:
                    yield {
                        "id": Path(row["Android"]).stem,
                        "name": row["Screen"],
                        "group": row["Group"],
                        "file": row["iOS"],
                        "view": row["Mode"],
                        "relationship": row["Coverage"],
                        "note": row["Note"],
                        "src": image(root, row["iOS"], assets),
                    }
    else:
        for path in sorted(root.glob("*.png")):
            yield {
                "id": path.stem,
                "name": path.stem,
                "group": "iOS",
                "file": path.name,
                "view": "Light",
                "relationship": "Unverified filename match",
                "src": image(root, path.name, assets),
            }


def ios_view(frame):
    if frame["preset"] == "reference":
        return frame["mode"].title()
    if frame["mode"] == "light":
        return {"large": "Large text", "wide": "Wide"}.get(frame["preset"])
    return None


def comparisons(current, previous, ios):
    sets = {"Captures": [(None, frame) for frame in current.values()]}
    if previous is not None:
        sets["Before / after"] = [
            (previous.get(k), current.get(k))
            for k in dict.fromkeys([*current, *previous])
        ]
    modes = {}
    for key, frame in current.items():
        if frame["mode"] in ("light", "dark"):
            modes.setdefault(key[:2] + key[3:], {})[frame["mode"]] = frame
    sets["Light / dark"] = [
        (pair.get("light"), pair.get("dark")) for pair in modes.values()
    ]
    if ios is not None:
        mapped = {}
        for ref in ios:
            if ref["id"]:
                mapped.setdefault((ref["id"], ref["view"]), []).append(ref)
        pairs = []
        used = set()
        for frame in current.values():
            key = (frame["id"], ios_view(frame))
            pairs.extend((ref, frame) for ref in mapped.get(key, [None]))
            used.add(key)
        pairs.extend((f, None) for f in ios if (f["id"], f["view"]) not in used)
        sets["iOS / Android"] = pairs
    return sets


def build(root, output, before=None, ios=None):
    if any(output.resolve() == path.resolve() for path in (root, before, ios) if path):
        msg = "Choose an output directory separate from the captures"
        raise ValueError(msg)
    assets = output / "images"
    assets.mkdir(parents=True, exist_ok=True)
    current = captures(root, assets)
    previous = captures(before, assets) if before else None
    refs = list(ios_frames(ios, assets)) if ios else None
    if refs == []:
        msg = "Expected a comparison.csv or PNGs in the iOS directory"
        raise ValueError(msg)
    sets = comparisons(current, previous, refs)
    # Inline metadata so file:// needs no fetch, server or network connection.
    payload = json.dumps(sets, ensure_ascii=False, allow_nan=False).replace(
        "<", "\\u003c"
    )
    template = Path(__file__).with_suffix(".html").read_text(encoding="utf-8")
    (output / "index.html").write_text(
        template.replace("__LAB_DATA__", payload), encoding="utf-8"
    )
    return sets


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "capture", type=Path, help="directory containing manifest.json and its PNGs"
    )
    parser.add_argument(
        "--output",
        type=Path,
        required=True,
        help="destination for index.html and images/",
    )
    parser.add_argument(
        "--before", type=Path, help="earlier capture directory (read-only)"
    )
    parser.add_argument(
        "--ios",
        type=Path,
        help="comparison.csv directory or flat light-mode PNG directory",
    )
    args = parser.parse_args()
    try:
        sets = build(args.capture, args.output, args.before, args.ios)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))
    missing = sum(not frame["src"] for _, frame in sets["Captures"])
    sys.stdout.write(
        f"{args.output / 'index.html'}: {len(sets['Captures'])} captures ({missing} missing PNGs)\n"
    )
    if missing:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
