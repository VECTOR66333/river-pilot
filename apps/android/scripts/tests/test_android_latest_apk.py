"""android-latest-apk.sh against a gh that keeps releases in a file."""

import base64
import hashlib
import json
import os
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "android-latest-apk.sh"
REPOSITORY = "example/repo"
ASSET = "river-pilot-android.apk"
LATEST = "river-pilot-android/latest"
STAGED = f"staged-{ASSET}"
PREVIOUS = f"previous-{ASSET}"

# The calls android-latest-apk.sh makes, and no others. An asset's bytes are kept under
# its id, as GitHub keeps them when the asset is renamed.
FAKE_GH = textwrap.dedent(
    """\
    #!/usr/bin/env python3
    import base64, hashlib, json, os, signal, sys

    state_path = os.environ["FAKE_GH_STATE"]
    with open(state_path) as handle:
        state = json.load(handle)
    args = sys.argv[1:]
    releases = state["releases"]
    latest = "river-pilot-android/latest"
    assets_path = "repos/example/repo/releases/assets/"
    tags_path = "repos/example/repo/releases/tags/"

    def asset_with(asset_id):
        for release in releases.values():
            for asset in release["assets"]:
                if asset["id"] == asset_id:
                    return release, asset
        sys.exit(f"gh: no asset {asset_id} (HTTP 404)")

    def option(name):
        return args[args.index(name) + 1]

    if args[0] == "release":
        action, subject = args[1], args[2]
        assert action in ("download", "upload") and option("--repo") == "example/repo", args
        if action == "upload":
            subject = os.path.basename(args[3])
    elif args[1:3] == ["--method", "PATCH"]:
        assert args[3].startswith(assets_path) and args[4] == "-f" and args[5].startswith("name="), args
        action, subject = "rename", args[5][len("name="):]
    elif args[1:3] == ["--method", "DELETE"]:
        assert args[3].startswith(assets_path) and len(args) == 4, args
        action, subject = "delete", asset_with(int(args[3][len(assets_path):]))[1]["name"]
    elif args[1].startswith(tags_path):
        assert len(args) == 2, args
        action, subject = "view", args[1][len(tags_path):]
    else:
        assert args[1:] == ["--paginate", "repos/example/repo/releases?per_page=100"], args
        action, subject = "list", ""
    position = len(state["calls"])
    state["calls"].append(f"{action} {subject}".strip())
    # "#n" fails the nth call of the run before it does anything, and so does the name
    # of its action; "#n lost" lets the call take effect first, as when GitHub's answer
    # does not arrive.
    refused = f"#{position}" in state["fail"] or action in state["fail"]
    failing = refused or f"#{position} lost" in state["fail"]

    def end(output=None):
        # Whether the latest page's download address served an APK once this call ended.
        state["served"].append(
            any(
                asset["name"] == "river-pilot-android.apk" and asset["state"] == "uploaded"
                for asset in releases.get(latest, {"assets": []})["assets"]
            )
        )
        if failing:
            state["fired"].append(position)
        with open(state_path, "w") as handle:
            json.dump(state, handle)
        if failing:
            sys.exit(f"gh: {action} failed: HTTP 502")
        if output is not None:
            print(output)
        sys.exit()

    if refused:
        end()
    if action == "list":
        end(json.dumps(list(releases.values())))
    if action == "view":
        if subject not in releases or releases[subject]["draft"]:
            sys.exit("gh: Not Found (HTTP 404)")
        end(json.dumps(releases[subject]))
    if action == "rename":
        release, asset = asset_with(int(args[3][len(assets_path):]))
        if any(other["name"] == subject for other in release["assets"]):
            sys.exit(f"gh: {subject} already exists (HTTP 422)")
        asset["name"] = subject
        # The job is cancelled while the page's APK is set aside: the runner signals the
        # script, which is this call's parent.
        if state.pop("cancel_once_set_aside", False) and subject.startswith("previous-"):
            os.kill(os.getppid(), signal.SIGTERM)
        end()
    if action == "delete":
        release, asset = asset_with(int(args[3][len(assets_path):]))
        release["assets"].remove(asset)
        end()
    if action == "download":
        assert option("--pattern") == "river-pilot-android.apk", args
        (asset,) = [a for a in releases[subject]["assets"] if a["name"] == option("--pattern")]
        raw = base64.b64decode(state["bytes"][str(asset["id"])])
        if state.get("corrupt_download"):
            raw = b"corrupt " + raw
        with open(os.path.join(option("--dir"), asset["name"]), "wb") as handle:
            handle.write(raw)
        end()
    assert action == "upload" and args[2] == latest, args
    if any(asset["name"] == subject for asset in releases[latest]["assets"]):
        sys.exit(f"gh: {subject} already exists (HTTP 422)")
    with open(args[3], "rb") as handle:
        raw = handle.read()
    # An upload GitHub stores wrongly, once.
    if state.pop("corrupt_upload", False):
        raw = b"corrupt " + raw
    asset_id = max([0, *(int(key) for key in state["bytes"])]) + 1
    state["bytes"][str(asset_id)] = base64.b64encode(raw).decode("ascii")
    releases[latest]["assets"].append(
        {
            "id": asset_id,
            "name": subject,
            "state": "uploaded",
            "digest": "sha256:" + hashlib.sha256(raw).hexdigest(),
        }
    )
    # A publisher that moves the page while the APK uploads.
    if "move_during_upload" in state:
        releases[latest]["body"] = state.pop("move_during_upload")
    end()
    """
)


def body(version_code):
    """A latest page's text as android-publish.sh writes it."""
    return (
        f"<!-- river-pilot-android version code: {version_code} -->\n"
        f"The current River Pilot Android release is **{version_code}**.\n"
    )


class AndroidLatestApkTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        root = Path(self.directory.name)
        bin_directory = root / "bin"
        bin_directory.mkdir()
        gh = bin_directory / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
        self.state_path = root / "state.json"
        self.path = f"{bin_directory}{os.pathsep}{os.environ['PATH']}"
        self.reset()

    def reset(self):
        """Releases 7 and 8, and a latest page that names 7 and carries its APK."""
        self.state = {
            "releases": {},
            "bytes": {},
            "calls": [],
            "served": [],
            "fail": [],
            "fired": [],
        }
        self.add_release(7, b"apk 7")
        self.add_release(8, b"apk 8")
        self.state["releases"][LATEST] = {
            "tag_name": LATEST,
            "draft": False,
            "body": body(7),
            "assets": [self.asset(ASSET, b"apk 7")],
        }
        self.save()

    def asset(self, name, raw, *, state="uploaded", digest=True):
        asset_id = len(self.state["bytes"]) + 1
        self.state["bytes"][str(asset_id)] = base64.b64encode(raw).decode("ascii")
        return {
            "id": asset_id,
            "name": name,
            "state": state,
            "digest": "sha256:" + hashlib.sha256(raw).hexdigest() if digest else None,
        }

    def add_release(self, version_code, apk, *, digest=True):
        tag = f"river-pilot-android/{version_code}"
        self.state["releases"][tag] = {
            "tag_name": tag,
            "draft": False,
            "body": "",
            "assets": [
                self.asset(ASSET, apk, digest=digest),
                self.asset("SHA256SUMS", b"sums"),
            ],
        }

    def page(self):
        return self.state["releases"][LATEST]

    def save(self):
        self.state_path.write_text(json.dumps(self.state))

    def load(self):
        self.state = json.loads(self.state_path.read_text())

    def run_script(self):
        result = subprocess.run(
            [str(SCRIPT)],
            env={
                "PATH": self.path,
                "FAKE_GH_STATE": str(self.state_path),
                "GITHUB_REPOSITORY": REPOSITORY,
            },
            capture_output=True,
            text=True,
            check=False,
        )
        self.load()
        return result

    def fail_call(self, position, *, lost):
        self.state["fail"].append(f"#{position} lost" if lost else f"#{position}")
        self.save()

    def on_page(self):
        """The latest page's assets by name, as the bytes its download address serves."""
        return {
            asset["name"]: base64.b64decode(self.state["bytes"][str(asset["id"])])
            for asset in self.page()["assets"]
        }

    def carries(self, apk):
        """Whether the latest page holds this APK under its own name, and nothing else."""
        return self.on_page() == {ASSET: apk}

    def changes(self, since=0):
        """The calls from this position on that changed a release."""
        return [
            call
            for call in self.state["calls"][since:]
            if call.split()[0] in ("rename", "delete", "upload")
        ]

    def unserved(self, since=0):
        """The calls from this position on after which the latest page served no APK."""
        calls, served = self.state["calls"][since:], self.state["served"][since:]
        return [call for call, was in zip(calls, served, strict=True) if not was]

    def test_page_moved_by_a_publisher_gets_the_apk_it_names(self):
        self.page()["body"] = body(8)
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 8")
        # Without an APK only between the two renames, never for as long as an upload takes.
        assert self.unserved() == [f"rename {PREVIOUS}"]

    def test_page_from_before_it_carried_an_apk_gets_one(self):
        self.page()["assets"] = []
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 7")

    def test_page_moved_back_gets_the_older_apk(self):
        self.page()["body"] = body(8)
        self.save()
        assert self.run_script().returncode == 0
        self.page()["body"] = body(7)
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 7")

    def test_page_that_carries_its_apk_is_left_alone(self):
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 7")
        assert self.changes() == []

    def test_no_latest_page_is_nothing_to_do(self):
        del self.state["releases"][LATEST]
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.state["calls"] == ["list"]

    def test_page_it_cannot_read_is_left_alone(self):
        for unreadable in ("edited by hand", body(9)):
            with self.subTest(unreadable=unreadable):
                self.reset()
                self.page()["body"] = unreadable
                self.save()
                result = self.run_script()
                assert result.returncode != 0
                assert self.carries(b"apk 7")
                assert self.changes() == []

    def test_page_it_cannot_read_still_gets_back_the_apk_set_aside(self):
        self.page()["body"] = "edited by hand"
        self.page()["assets"] = [
            self.asset(PREVIOUS, b"apk 7"),
            self.asset(STAGED, b"apk 8"),
        ]
        self.save()
        result = self.run_script()
        assert result.returncode != 0
        assert self.on_page()[ASSET] == b"apk 7"

    def test_download_that_is_not_the_release_apk_is_not_published(self):
        self.page()["body"] = body(8)
        self.state["corrupt_download"] = True
        self.save()
        result = self.run_script()
        assert result.returncode != 0
        assert self.carries(b"apk 7")
        assert self.changes() == []

    def test_page_moved_while_its_apk_uploaded_keeps_the_apk_it_had(self):
        self.add_release(9, b"apk 9")
        self.page()["body"] = body(8)
        self.state["move_during_upload"] = body(9)
        self.save()
        result = self.run_script()
        assert result.returncode != 0
        assert self.on_page()[ASSET] == b"apk 7"

        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 9")

    def test_page_serves_an_apk_whichever_call_fails(self):
        self.page()["body"] = body(8)
        self.save()
        assert self.run_script().returncode == 0
        calls = self.state["calls"]
        for position, call in enumerate(calls):
            for lost in (False, True):
                with self.subTest(call=call, lost=lost):
                    self.reset()
                    self.page()["body"] = body(8)
                    self.fail_call(position, lost=lost)
                    failed = self.run_script()
                    assert self.state["fired"] == [position]
                    assert self.state["calls"][position] == call
                    # One failure never costs the page its APK: the old one or the new.
                    assert self.on_page().get(ASSET) in (b"apk 7", b"apk 8")
                    # Only a failure after the page has its new APK may pass.
                    if failed.returncode == 0:
                        assert self.on_page()[ASSET] == b"apk 8"

                    rerun = len(self.state["calls"])
                    result = self.run_script()
                    assert result.returncode == 0, result.stderr
                    assert self.carries(b"apk 8")
                    assert self.unserved(rerun) in ([], [f"rename {PREVIOUS}"])

    def test_rerun_serves_an_apk_again_before_it_removes_or_uploads_anything(self):
        self.page()["body"] = body(8)
        self.save()
        assert self.run_script().returncode == 0
        renames = [
            position
            for position, call in enumerate(self.state["calls"])
            if call == f"rename {ASSET}"
        ]
        self.reset()
        self.page()["body"] = body(8)
        # The new APK cannot take its name, and the old one cannot be put back.
        self.fail_call(renames[0], lost=False)
        self.fail_call(renames[0] + 2, lost=False)
        failed = self.run_script()
        assert failed.returncode != 0
        assert sorted(self.on_page()) == sorted([PREVIOUS, STAGED])

        rerun = len(self.state["calls"])
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 8")
        calls, served = self.state["calls"][rerun:], self.state["served"][rerun:]
        until_served = calls[: served.index(True)]
        assert [
            call for call in until_served if call.split()[0] in ("delete", "upload")
        ] == []
        # The upload the failed run finished is used, not repeated.
        assert f"upload {STAGED}" not in calls

    def test_copy_set_aside_is_served_again_and_a_stale_upload_is_not(self):
        # As a run for another release could leave the page: its APK set aside, and that
        # release's upload beside it.
        self.page()["body"] = body(8)
        self.page()["assets"] = [
            self.asset(PREVIOUS, b"apk 7"),
            self.asset(STAGED, b"another apk"),
        ]
        self.save()
        self.state["fail"] = ["upload"]
        self.save()
        failed = self.run_script()
        assert failed.returncode != 0
        assert self.carries(b"apk 7")

        self.state["fail"] = []
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 8")

    def test_upload_that_never_finished_is_replaced(self):
        self.page()["body"] = body(8)
        self.page()["assets"].append(
            self.asset(STAGED, b"apk", state="open", digest=False)
        )
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 8")

    def test_apk_github_reports_no_digest_for_is_not_taken_for_current(self):
        self.page()["assets"] = [self.asset(ASSET, b"apk 6", digest=False)]
        self.save()
        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 7")

    def test_release_apk_github_reports_no_digest_for_is_not_guessed(self):
        self.add_release(9, b"apk 9", digest=False)
        self.page()["body"] = body(9)
        self.save()
        result = self.run_script()
        assert result.returncode != 0
        assert self.carries(b"apk 7")
        assert self.changes() == []

    def test_upload_github_did_not_store_as_sent_is_not_put_in_place(self):
        self.page()["body"] = body(8)
        self.state["corrupt_upload"] = True
        self.save()
        result = self.run_script()
        assert result.returncode != 0
        assert self.on_page()[ASSET] == b"apk 7"

        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 8")

    def test_cancelled_swap_puts_the_old_apk_back(self):
        self.page()["body"] = body(8)
        self.state["cancel_once_set_aside"] = True
        self.save()
        result = self.run_script()
        assert result.returncode != 0
        assert self.on_page()[ASSET] == b"apk 7"

        result = self.run_script()
        assert result.returncode == 0, result.stderr
        assert self.carries(b"apk 8")


if __name__ == "__main__":
    unittest.main()
