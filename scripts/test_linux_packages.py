#!/usr/bin/env python3
"""Tests for `scripts/linux-packages.sh`, `.github/actions/nfpm/action.yml`,
and the generated `.deb`/`.rpm` package configurations and wrappers."""

from __future__ import annotations

import io
import json
import os
import re
import stat
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

import yaml

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
LINUX_PACKAGES = SCRIPTS / "linux-packages.sh"
NFPM_ACTION = ROOT / ".github" / "actions" / "nfpm" / "action.yml"
ICONS_DIR = ROOT / "apps" / "desktop" / "src-tauri" / "icons"
LICENSE_FILE = ROOT / "LICENSE"


def make_fake_bundle_tar(dest: Path, version: str = "0.0.0+261205-deadbeef") -> None:
    bundle_json = json.dumps(
        {
            "CFBundleIdentifier": "ai.river.pilot",
            "RiverPilotBuildID": "261205-deadbeef",
            "RiverPilotVersion": version,
            "RiverPilotCapabilities": [
                "bg_verify_sweep",
                "migration_recovery",
                "river_pilot_events",
            ],
            "RiverPilotBuildTimestamp": "1796497800",
        }
    ).encode()
    entries = {
        "River Pilot/river-pilot": (b"#!/bin/sh\nexit 0\n", 0o755),
        "River Pilot/river-pilot-installer": (b"#!/bin/sh\nexit 0\n", 0o755),
        "River Pilot/THIRD-PARTY-NOTICES.txt": (
            b"THIRD-PARTY SOFTWARE IN THIS BUILD\n",
            0o644,
        ),
        "River Pilot/icon.png": (b"\x89PNG\r\n\x1a\n", 0o644),
        "River Pilot/bundle.json": (bundle_json, 0o644),
        "River Pilot/daemon/linux-x86_64/river-pilot-daemon": (
            b"#!/bin/sh\nexit 0\n",
            0o755,
        ),
        "River Pilot/daemon/linux-aarch64/river-pilot-daemon": (
            b"#!/bin/sh\nexit 0\n",
            0o755,
        ),
    }
    with tarfile.open(dest, "w:gz") as tf:
        for name, (data, mode) in entries.items():
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = mode
            tf.addfile(info, io.BytesIO(data))


def write_fake_nfpm(path: Path, capture_dir: Path) -> None:
    """Stub `nfpm` that captures each generated YAML config and staged files."""
    script = f"""#!/usr/bin/env python3
import json, shutil, sys
from pathlib import Path

args = sys.argv[1:]
assert args[0] == "package", args
packager = args[args.index("--packager") + 1]
config = Path(args[args.index("--config") + 1])
target = Path(args[args.index("--target") + 1])

out = Path({str(capture_dir)!r}) / packager
out.mkdir(parents=True, exist_ok=True)
shutil.copy2(config, out / "nfpm.yaml")

# Snapshot the staged files referenced by the config before linux-packages.sh
# removes its temporary staging directory.
import yaml
cfg = yaml.safe_load(config.read_text())
snapshot = {{}}
for item in cfg["contents"]:
    src = Path(item["src"])
    assert src.is_file(), f"missing staged file {{src}}"
    dst = item["dst"]
    if dst.endswith(("/bundle.json", ".desktop", ".metainfo.xml", "-window", ".repo")) or dst.startswith("/usr/bin/"):
        snapshot[dst] = src.read_text()
(out / "files.json").write_text(json.dumps(snapshot, indent=2))
for hook_name, hook_path in (cfg.get("scripts") or {{}}).items():
    assert Path(hook_path).is_file(), f"missing hook {{hook_name}}: {{hook_path}}"
    shutil.copy2(hook_path, out / f"hook-{{hook_name}}.sh")

target.write_bytes(f"fake-{{packager}}-payload".encode())
"""
    path.write_text(script)
    path.chmod(stat.S_IRWXU)


def write_validator_stubs(bin_dir: Path, capture_dir: Path) -> None:
    """Stub `dpkg-deb` and `rpm` so `linux-packages.sh` verification works on
    hosts that already have real `dpkg-deb`/`rpm` (such as Ubuntu CI runners)
    while validating the fake nFPM payloads."""
    bin_dir.mkdir(parents=True, exist_ok=True)
    dpkg_stub = bin_dir / "dpkg-deb"
    dpkg_stub.write_text(
        f"""#!/usr/bin/env python3
import sys
from pathlib import Path
import yaml

assert sys.argv[1] == "-f", sys.argv
field = sys.argv[3]
cfg = yaml.safe_load((Path({str(capture_dir)!r}) / "deb" / "nfpm.yaml").read_text())
if field == "Package":
    print(cfg["name"])
elif field == "Architecture":
    print(cfg["arch"])
elif field == "Version":
    print(f"{{cfg['version']}}-{{cfg['release']}}")
else:
    raise SystemExit(f"unexpected dpkg-deb field: {{field}}")
"""
    )
    dpkg_stub.chmod(stat.S_IRWXU)

    rpm_stub = bin_dir / "rpm"
    rpm_stub.write_text(
        f"""#!/usr/bin/env python3
import sys
from pathlib import Path
import yaml

cfg = yaml.safe_load((Path({str(capture_dir)!r}) / "rpm" / "nfpm.yaml").read_text())
if sys.argv[1] == "--dbpath":
    action = sys.argv[3]
    if action == "--import":
        assert Path(sys.argv[4]).is_file(), sys.argv
        raise SystemExit(0)
    if action == "--checksig":
        assert cfg.get("rpm", {{}}).get("signature", {{}}).get("key_file"), "unsigned rpm"
        print(f"{{sys.argv[4]}}: digests signatures OK")
        raise SystemExit(0)
    raise SystemExit(f"unexpected rpm --dbpath action: {{sys.argv}}")
assert sys.argv[1] == "-qp" and sys.argv[2] == "--qf", sys.argv
fmt = sys.argv[3]
arch_map = {{"amd64": "x86_64", "arm64": "aarch64"}}
if fmt == "%{{NAME}}\\\\n":
    print(cfg["name"])
elif fmt == "%{{ARCH}}\\\\n":
    print(arch_map[cfg["arch"]])
elif fmt == "%{{VERSION}}-%{{RELEASE}}\\\\n":
    print(f"{{cfg['version']}}-{{cfg['release']}}")
elif fmt == "%{{SIGPGP:pgpsig}}%{{RSAHEADER:pgpsig}}%{{DSAHEADER:pgpsig}}\\\\n":
    if cfg.get("rpm", {{}}).get("signature", {{}}).get("key_file"):
        print("RSA/SHA256, fake-sig-id")
    else:
        print("(none)(none)(none)")
else:
    raise SystemExit(f"unexpected rpm query format: {{fmt!r}}")
"""
    )
    rpm_stub.chmod(stat.S_IRWXU)


class LinuxPackagesTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory(prefix="river-pilot-linux-pkgs-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bundle_tar = self.root / "River-Pilot-linux-desktop-x86_64.tar.gz"
        make_fake_bundle_tar(self.bundle_tar)
        self.capture = self.root / "capture"
        self.fake_nfpm = self.root / "nfpm"
        write_fake_nfpm(self.fake_nfpm, self.capture)
        self.stub_bin = self.root / "stub-bin"
        write_validator_stubs(self.stub_bin, self.capture)
        self.out_dir = self.root / "out"

    def run_packager(
        self,
        arch: str,
        *,
        extra_args: list[str] | None = None,
        extra_env: dict[str, str] | None = None,
        **overrides: str,
    ) -> subprocess.CompletedProcess[str]:
        opts = {
            "--bundle-tar": str(self.bundle_tar),
            "--arch": arch,
            "--deb-version": "0.0.0.20261205.191000+gdeadbeef-1",
            "--rpm-version": "0.0.0.20261205.191000",
            "--rpm-release": "1.gdeadbeef",
            "--icons-dir": str(ICONS_DIR),
            "--license": str(LICENSE_FILE),
            "--out-dir": str(self.out_dir),
            "--nfpm": str(self.fake_nfpm),
        }
        opts.update(overrides)
        cmd = ["bash", str(LINUX_PACKAGES)]
        for k, v in opts.items():
            cmd.extend([k, v])
        if extra_args:
            cmd.extend(extra_args)
        # Prepend stub dpkg-deb/rpm ahead of host validators (e.g. Ubuntu's
        # /usr/bin/dpkg-deb) so fake nFPM payloads validate deterministically.
        env = {**os.environ, "PATH": f"{self.stub_bin}:{os.environ['PATH']}"}
        env.pop("NFPM_RPM_PASSPHRASE", None)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(cmd, capture_output=True, text=True, check=False, env=env, timeout=30)

    def test_generates_expected_deb_and_rpm_configs_for_x86_64_and_aarch64(self) -> None:
        for arch, expected_nfpm_arch in (("x86_64", "amd64"), ("aarch64", "arm64")):
            with self.subTest(arch=arch):
                res = self.run_packager(arch)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertTrue((self.out_dir / f"River-Pilot-linux-{arch}.deb").is_file())
                self.assertTrue((self.out_dir / f"River-Pilot-linux-{arch}.rpm").is_file())

                deb_cfg = yaml.safe_load((self.capture / "deb" / "nfpm.yaml").read_text())
                rpm_cfg = yaml.safe_load((self.capture / "rpm" / "nfpm.yaml").read_text())

                self.assertEqual(deb_cfg["name"], "river-pilot")
                self.assertEqual(deb_cfg["arch"], expected_nfpm_arch)
                self.assertEqual(deb_cfg["version"], "0.0.0.20261205.191000+gdeadbeef")
                self.assertEqual(deb_cfg["release"], "1")
                self.assertIn("libc6 (>= 2.35)", deb_cfg["depends"])
                self.assertIn("libwebkit2gtk-4.1-0", deb_cfg["depends"])
                self.assertIn("libgtk-3-0t64 | libgtk-3-0", deb_cfg["depends"])
                self.assertIn("libdbus-1-3", deb_cfg["depends"])

                self.assertEqual(rpm_cfg["name"], "river-pilot")
                self.assertEqual(rpm_cfg["arch"], expected_nfpm_arch)
                self.assertEqual(rpm_cfg["version"], "0.0.0.20261205.191000")
                self.assertEqual(rpm_cfg["release"], "1.gdeadbeef")
                self.assertIn("libwebkit2gtk-4.1.so.0()(64bit)", rpm_cfg["depends"])
                self.assertIn("libgtk-3.so.0()(64bit)", rpm_cfg["depends"])
                self.assertIn("libdbus-1.so.3()(64bit)", rpm_cfg["depends"])
                self.assertIn("libc.so.6(GLIBC_2.35)(64bit)", rpm_cfg["depends"])

                expected_dsts = {
                    "/usr/lib/river-pilot/river-pilot",
                    "/usr/lib/river-pilot/river-pilot-installer",
                    "/usr/lib/river-pilot/river-pilot-window",
                    "/usr/lib/river-pilot/bundle.json",
                    "/usr/lib/river-pilot/THIRD-PARTY-NOTICES.txt",
                    "/usr/lib/river-pilot/icon.png",
                    "/usr/lib/river-pilot/daemon/linux-x86_64/river-pilot-daemon",
                    "/usr/lib/river-pilot/daemon/linux-aarch64/river-pilot-daemon",
                    "/usr/bin/river-pilot",
                    "/usr/share/applications/ai.river.pilot.desktop",
                    "/usr/share/metainfo/ai.river.pilot.metainfo.xml",
                    "/usr/share/icons/hicolor/32x32/apps/ai.river.pilot.png",
                    "/usr/share/icons/hicolor/64x64/apps/ai.river.pilot.png",
                    "/usr/share/icons/hicolor/128x128/apps/ai.river.pilot.png",
                    "/usr/share/icons/hicolor/256x256/apps/ai.river.pilot.png",
                    "/usr/share/icons/hicolor/scalable/apps/ai.river.pilot.svg",
                    "/usr/share/doc/river-pilot/THIRD-PARTY-NOTICES.txt",
                    "/usr/share/licenses/river-pilot/LICENSE",
                }
                self.assertEqual({c["dst"] for c in deb_cfg["contents"]}, expected_dsts)
                self.assertEqual({c["dst"] for c in rpm_cfg["contents"]}, expected_dsts)

                deb_files = json.loads((self.capture / "deb" / "files.json").read_text())
                rpm_files = json.loads((self.capture / "rpm" / "files.json").read_text())
                self.assertEqual(
                    json.loads(deb_files["/usr/lib/river-pilot/bundle.json"])[
                        "RiverPilotPackageManager"
                    ],
                    "deb",
                )
                self.assertEqual(
                    json.loads(rpm_files["/usr/lib/river-pilot/bundle.json"])[
                        "RiverPilotPackageManager"
                    ],
                    "rpm",
                )
                desktop = deb_files["/usr/share/applications/ai.river.pilot.desktop"]
                self.assertIn('Exec="/usr/lib/river-pilot/river-pilot-window" %U', desktop)
                self.assertIn("Icon=ai.river.pilot", desktop)
                self.assertIn("MimeType=x-scheme-handler/river-pilot;", desktop)
                self.assertIn("StartupWMClass=river-pilot", desktop)

                metainfo = deb_files["/usr/share/metainfo/ai.river.pilot.metainfo.xml"]
                self.assertIn("<id>ai.river.pilot</id>", metainfo)
                self.assertIn('<developer id="ai.river.pilot">', metainfo)
                self.assertIn("<name>River Pilot Maintainers</name>", metainfo)
                self.assertIn(
                    '<launchable type="desktop-id">ai.river.pilot.desktop</launchable>',
                    metainfo,
                )
                self.assertIn('<icon type="stock">ai.river.pilot</icon>', metainfo)
                self.assertIn("<pkgname>river-pilot</pkgname>", metainfo)
                self.assertEqual(rpm_cfg["vendor"], "River Pilot")
                self.assertEqual(
                    rpm_cfg["rpm"]["summary"],
                    "A desktop harness for teams of coding agents",
                )

                cli = deb_files["/usr/bin/river-pilot"]
                self.assertIn("/usr/lib/river-pilot/river-pilot-window", cli)
                self.assertIn("--river-pilot-launch-check", cli)
                window = deb_files["/usr/lib/river-pilot/river-pilot-window"]
                self.assertIn("RIVER_PILOT_HUB_COMMAND", window)

    def test_rejects_invalid_versions_and_unsupported_arch(self) -> None:
        bad_cases = [
            {"--arch": "riscv64"},
            {"--rpm-version": "0.0.0+261205-deadbeef"},
            {"--rpm-release": "1-bad"},
            {"--deb-version": "not-a-deb-version"},
            {"--deb-version": "0.0.0.20261205.191000"},
        ]
        for overrides in bad_cases:
            with self.subTest(overrides=overrides):
                arch = overrides.pop("--arch", "x86_64")
                res = self.run_packager(arch, **overrides)
                self.assertNotEqual(res.returncode, 0, f"expected failure for {overrides}")

    def test_supports_custom_flavor_overrides_without_path_collisions(self) -> None:
        custom_tar = self.root / "Example-Pilot-linux-desktop-x86_64.tar.gz"
        with tempfile.TemporaryDirectory() as td:
            bundle = Path(td) / "Example Pilot"
            (bundle / "daemon" / "linux-x86_64").mkdir(parents=True)
            (bundle / "daemon" / "linux-aarch64").mkdir(parents=True)
            for rel in (
                "example-pilot",
                "example-pilot-installer",
                "daemon/linux-x86_64/example-pilot-daemon",
                "daemon/linux-aarch64/example-pilot-daemon",
            ):
                p = bundle / rel
                p.write_text("#!/bin/sh\nexit 0\n")
                p.chmod(0o755)
            (bundle / "THIRD-PARTY-NOTICES.txt").write_text("Apache-2.0\n")
            (bundle / "bundle.json").write_text(
                json.dumps(
                    {
                        "CFBundleIdentifier": "org.example.pilot",
                        "RiverPilotBuildID": "261205-deadbeef",
                        "RiverPilotVersion": "0.0.0+261205-deadbeef",
                    }
                )
            )
            with tarfile.open(custom_tar, "w:gz") as tf:
                tf.add(bundle, arcname="Example Pilot")

        res = self.run_packager(
            "x86_64",
            **{
                "--bundle-tar": str(custom_tar),
                "--package-name": "example-pilot",
                "--product-name": "Example Pilot",
                "--bundle-dir-name": "Example Pilot",
                "--bundle-id": "org.example.pilot",
                "--executable-name": "example-pilot",
                "--installer-name": "example-pilot-installer",
                "--daemon-name": "example-pilot-daemon",
                "--url-scheme": "example-pilot",
                "--asset-prefix": "Example-Pilot-linux",
                "--vendor": "Example Org",
                "--maintainer": "Example Org <pkg@example.org>",
                "--homepage": "https://example.org/pilot",
                "--developer-id": "org.example",
                "--developer-name": "Example Org",
            },
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertTrue((self.out_dir / "Example-Pilot-linux-x86_64.deb").is_file())
        self.assertTrue((self.out_dir / "Example-Pilot-linux-x86_64.rpm").is_file())
        deb_cfg = yaml.safe_load((self.capture / "deb" / "nfpm.yaml").read_text())
        self.assertEqual(deb_cfg["name"], "example-pilot")
        self.assertEqual(deb_cfg["vendor"], "Example Org")
        dsts = {entry["dst"] for entry in deb_cfg["contents"]}
        for expected in (
            "/usr/lib/example-pilot/example-pilot",
            "/usr/lib/example-pilot/example-pilot-installer",
            "/usr/lib/example-pilot/example-pilot-window",
            "/usr/lib/example-pilot/daemon/linux-x86_64/example-pilot-daemon",
            "/usr/lib/example-pilot/daemon/linux-aarch64/example-pilot-daemon",
            "/usr/bin/example-pilot",
            "/usr/share/applications/org.example.pilot.desktop",
            "/usr/share/metainfo/org.example.pilot.metainfo.xml",
            "/usr/share/icons/hicolor/256x256/apps/org.example.pilot.png",
            "/usr/share/doc/example-pilot/THIRD-PARTY-NOTICES.txt",
            "/usr/share/licenses/example-pilot/LICENSE",
        ):
            self.assertIn(expected, dsts)
        deb_files = json.loads((self.capture / "deb" / "files.json").read_text())
        self.assertIn("Name=Example Pilot", deb_files["/usr/share/applications/org.example.pilot.desktop"])
        self.assertIn("MimeType=x-scheme-handler/example-pilot;", deb_files["/usr/share/applications/org.example.pilot.desktop"])
        self.assertIn("<id>org.example.pilot</id>", deb_files["/usr/share/metainfo/org.example.pilot.metainfo.xml"])
        self.assertIn("<pkgname>example-pilot</pkgname>", deb_files["/usr/share/metainfo/org.example.pilot.metainfo.xml"])

    def test_optional_gpg_signing_and_self_registering_repo_flags(self) -> None:
        priv_key = self.root / "private.asc"
        priv_key.write_text("-----BEGIN PGP PRIVATE KEY BLOCK-----\nfake\n-----END PGP PRIVATE KEY BLOCK-----\n")
        pub_gpg = self.root / "river-pilot.gpg"
        pub_gpg.write_bytes(b"\x99\x01fake-binary-keyring")
        pub_asc = self.root / "river-pilot.asc"
        pub_asc.write_text("-----BEGIN PGP PUBLIC KEY BLOCK-----\nfake\n-----END PGP PUBLIC KEY BLOCK-----\n")

        res = self.run_packager(
            "x86_64",
            extra_env={"NFPM_RPM_PASSPHRASE": "test-pass"},
            **{
                "--gpg-key-file": str(priv_key),
                "--gpg-public-key-gpg": str(pub_gpg),
                "--gpg-public-key-asc": str(pub_asc),
                "--apt-repo-url": "https://packages.example.org/apt",
                "--rpm-repo-url": "https://packages.example.org/rpm",
            },
        )
        self.assertEqual(res.returncode, 0, res.stderr)

        deb_cfg = yaml.safe_load((self.capture / "deb" / "nfpm.yaml").read_text())
        rpm_cfg = yaml.safe_load((self.capture / "rpm" / "nfpm.yaml").read_text())
        self.assertNotIn("rpm", deb_cfg)
        self.assertEqual(rpm_cfg["rpm"]["signature"]["key_file"], str(priv_key.resolve()))

        deb_dsts = {e["dst"] for e in deb_cfg["contents"]}
        self.assertIn("/usr/share/keyrings/river-pilot.gpg", deb_dsts)
        deb_postinst = (self.capture / "deb" / "hook-postinstall.sh").read_text()
        self.assertIn("URIs: https://packages.example.org/apt", deb_postinst)
        self.assertIn("Signed-By: /usr/share/keyrings/river-pilot.gpg", deb_postinst)
        self.assertIn("repo_add_once:-true", deb_postinst)

        rpm_entries = {e["dst"]: e for e in rpm_cfg["contents"]}
        self.assertIn("/etc/pki/rpm-gpg/RPM-GPG-KEY-river-pilot", rpm_entries)
        self.assertIn("/etc/yum.repos.d/river-pilot.repo", rpm_entries)
        self.assertEqual(rpm_entries["/etc/yum.repos.d/river-pilot.repo"].get("type"), "config|noreplace")
        rpm_files = json.loads((self.capture / "rpm" / "files.json").read_text())
        repo_cfg = rpm_files["/etc/yum.repos.d/river-pilot.repo"]
        self.assertIn("baseurl=https://packages.example.org/rpm", repo_cfg)
        self.assertIn("gpgcheck=1", repo_cfg)
        self.assertIn("repo_gpgcheck=1", repo_cfg)
        self.assertIn("gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-river-pilot", repo_cfg)

        # Execute the real generated deb postinstall/postremove hooks under an
        # isolated DPKG_ROOT to verify install, upgrade, remove, purge, and
        # administrator customization lifecycles.
        postinst = self.capture / "deb" / "hook-postinstall.sh"
        postrm = self.capture / "deb" / "hook-postremove.sh"
        dpkg_root = self.root / "dpkg-root"
        sources_file = dpkg_root / "etc/apt/sources.list.d/river-pilot.sources"
        keyring_file = dpkg_root / "usr/share/keyrings/river-pilot.gpg"
        hook_env = {**os.environ, "DPKG_ROOT": str(dpkg_root)}

        # 1. Install creates .sources; upgrade keeps it intact.
        keyring_file.parent.mkdir(parents=True, exist_ok=True)
        keyring_file.write_bytes(b"keyring")
        r = subprocess.run(["sh", str(postinst), "configure"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(sources_file.is_file())
        r = subprocess.run(["sh", str(postrm), "upgrade", "0.0.1"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(sources_file.is_file())

        # 2. Remove deletes unmodified package-created .sources when key is removed.
        keyring_file.unlink()
        r = subprocess.run(["sh", str(postrm), "remove"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(sources_file.exists())

        # 3. Reinstall + purge also removes unmodified package-created .sources.
        keyring_file.write_bytes(b"keyring")
        r = subprocess.run(["sh", str(postinst), "configure"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(sources_file.is_file())
        keyring_file.unlink()
        r = subprocess.run(["sh", str(postrm), "purge"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(sources_file.exists())

        # 4. Admin-edited .sources with trailing blank lines referencing the
        #    deleted keyring gets Enabled: no inside that stanza (not a new paragraph).
        sources_file.parent.mkdir(parents=True, exist_ok=True)
        sources_file.write_text(
            "# Custom admin mirror\n"
            "Types: deb\n"
            "URIs: https://mirror.corp.example/apt\n"
            "Suites: ./\n"
            "Signed-By: /usr/share/keyrings/river-pilot.gpg\n"
            "\n"
            "\n"
        )
        r = subprocess.run(["sh", str(postrm), "remove"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(sources_file.is_file())
        disabled = sources_file.read_text()
        stanzas = [s for s in re.split(r"\n{2,}", disabled.strip("\n")) if s.strip()]
        self.assertEqual(len(stanzas), 1, f"expected single stanza, got: {disabled!r}")
        self.assertIn("https://mirror.corp.example/apt", stanzas[0])
        self.assertIn("Enabled: no", stanzas[0])

        # 5. Multi-stanza .sources: disable every stanza referencing the removed
        #    keyring (with or without existing Enabled:, including folded Signed-By)
        #    while leaving unrelated stanzas byte-identical.
        unrelated_stanza = (
            "Types: deb\n"
            "URIs: https://corp.example/apt\n"
            "Suites: stable\n"
            "Enabled: yes\n"
            "Signed-By: /etc/apt/keyrings/corp.gpg"
        )
        multi_text = (
            "Types: deb\n"
            "URIs: https://mirror1.corp.example/apt\n"
            "Suites: ./\n"
            "Signed-By: /usr/share/keyrings/river-pilot.gpg\n"
            "\n"
            f"{unrelated_stanza}\n"
            "\n"
            "Types: deb\n"
            "URIs: https://mirror2.corp.example/apt\n"
            "Suites: ./\n"
            "Enabled: yes\n"
            "Signed-By:\n"
            " /etc/apt/keyrings/other.gpg\n"
            " /usr/share/keyrings/river-pilot.gpg\n"
            "\n"
        )
        sources_file.write_text(multi_text)
        r = subprocess.run(["sh", str(postrm), "remove"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        multi_after = sources_file.read_text()
        multi_stanzas = [s for s in re.split(r"\n{2,}", multi_after.strip("\n")) if s.strip()]
        self.assertEqual(len(multi_stanzas), 3, f"expected 3 stanzas, got: {multi_after!r}")
        self.assertIn("https://mirror1.corp.example/apt", multi_stanzas[0])
        self.assertIn("Enabled: no", multi_stanzas[0])
        self.assertEqual(multi_stanzas[1], unrelated_stanza)
        self.assertIn("https://mirror2.corp.example/apt", multi_stanzas[2])
        self.assertIn("Enabled: no", multi_stanzas[2])
        self.assertNotIn("Enabled: yes", multi_stanzas[2])

        # 6. Admin-edited .sources using only a custom keyring is left byte-identical.
        custom_text = (
            "Types: deb\n"
            "URIs: https://mirror.corp.example/apt\n"
            "Suites: ./\n"
            "Signed-By: /etc/apt/keyrings/corp.gpg\n"
        )
        sources_file.write_text(custom_text)
        r = subprocess.run(["sh", str(postrm), "purge"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sources_file.read_text(), custom_text)

        # 7. Enterprise opt-out (/etc/default/river-pilot repo_add_once=false).
        sources_file.unlink()
        default_file = dpkg_root / "etc/default/river-pilot"
        default_file.parent.mkdir(parents=True, exist_ok=True)
        default_file.write_text("repo_add_once=false\n")
        r = subprocess.run(["sh", str(postinst), "configure"], env=hook_env, capture_output=True, text=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(sources_file.exists())

    def test_gpg_and_repo_flags_fail_closed_on_partial_or_insecure_config(self) -> None:
        pub_gpg = self.root / "river-pilot.gpg"
        pub_gpg.write_bytes(b"\x99\x01fake")
        pub_asc = self.root / "river-pilot.asc"
        pub_asc.write_text("-----BEGIN PGP PUBLIC KEY BLOCK-----\nfake\n-----END PGP PUBLIC KEY BLOCK-----\n")

        # Passphrase set without --gpg-key-file fails closed.
        res = self.run_packager("x86_64", extra_env={"NFPM_RPM_PASSPHRASE": "orphan-pass"})
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("NFPM_RPM_PASSPHRASE", res.stderr)

        # Missing --gpg-key-file fails closed.
        res = self.run_packager("x86_64", **{"--gpg-key-file": str(self.root / "missing.asc")})
        self.assertNotEqual(res.returncode, 0)

        # --apt-repo-url without --gpg-public-key-gpg fails closed.
        res = self.run_packager("x86_64", **{"--apt-repo-url": "https://packages.example.org/apt"})
        self.assertNotEqual(res.returncode, 0)

        # --rpm-repo-url without --gpg-public-key-asc fails closed.
        res = self.run_packager("x86_64", **{"--rpm-repo-url": "https://packages.example.org/rpm"})
        self.assertNotEqual(res.returncode, 0)

        # http:// rejected unless --allow-insecure-repo-url is passed.
        res = self.run_packager(
            "x86_64",
            **{
                "--gpg-public-key-gpg": str(pub_gpg),
                "--apt-repo-url": "http://127.0.0.1:18080/apt",
            },
        )
        self.assertNotEqual(res.returncode, 0)
        res = self.run_packager(
            "x86_64",
            extra_args=["--allow-insecure-repo-url"],
            **{
                "--gpg-public-key-gpg": str(pub_gpg),
                "--apt-repo-url": "http://127.0.0.1:18080/apt",
                "--gpg-public-key-asc": str(pub_asc),
                "--rpm-repo-url": "http://127.0.0.1:18080/rpm",
            },
        )
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_nfpm_action_pins_sha256_for_all_four_platforms(self) -> None:
        action = yaml.safe_load(NFPM_ACTION.read_text())
        install_step = next(
            s for s in action["runs"]["steps"] if s.get("name") == "Install nFPM"
        )
        run_script = install_step["run"]
        hashes = re.findall(r'sha256="([0-9a-f]{64})"', run_script)
        self.assertEqual(len(hashes), 4, "expected 4 pinned SHA-256 hashes (Linux/Darwin x64/arm64)")
        self.assertEqual(len(set(hashes)), 4, "each platform archive must have a distinct SHA-256")
        for target in ("Linux_x86_64", "Linux_arm64", "Darwin_x86_64", "Darwin_arm64"):
            self.assertIn(target, run_script)


if __name__ == "__main__":
    unittest.main()
