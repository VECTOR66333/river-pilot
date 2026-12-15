#!/usr/bin/env bash
# End-to-end Linux package smoke test for River Pilot `.deb` and `.rpm`
# packages on a Linux host (x86_64 or aarch64):
#   1. Inspects `.deb` metadata & contents (`dpkg-deb -I`/`-c`).
#   2. Installs the `.deb` on the Ubuntu/Debian host via `apt-get install`,
#      validates desktop entry, icons, notices, remote daemons, `bundle.json`
#      (`RiverPilotPackageManager == "deb"`), ELF glibc floor (<= 2.35),
#      `/usr/bin/river-pilot --river-pilot-launch-check`, and verifies that
#      `river-pilot-installer adopt` refuses the package-managed bundle cleanly,
#      then removes the package cleanly.
#   3. Installs, launch-checks, adopt-checks, and removes the `.rpm` inside
#      both Fedora and AlmaLinux 10 (+ EPEL 10) containers via Docker.
#
#   scripts/linux-package-smoke.sh \
#     --deb River-Pilot-linux-<arch>.deb \
#     --rpm River-Pilot-linux-<arch>.rpm \
#     --arch x86_64|aarch64 \
#     --version <0.0.0+YYMMDD-COMMIT8[.main]> \
#     [--skip-docker]
set -euo pipefail

deb='' rpm='' arch=$(uname -m) version='' skip_docker=false
el10_image="${RIVER_PILOT_EL10_IMAGE:-almalinux:10}"
fedora_image="${RIVER_PILOT_FEDORA_IMAGE:-fedora:latest}"

while [ $# -gt 0 ]; do
  case "$1" in
    --deb) deb=$2; shift 2 ;;
    --rpm) rpm=$2; shift 2 ;;
    --arch) arch=$2; shift 2 ;;
    --version) version=$2; shift 2 ;;
    --skip-docker) skip_docker=true; shift ;;
    *) echo "linux-package-smoke.sh: unknown argument $1" >&2; exit 64 ;;
  esac
done

: "${deb:?--deb is required}" "${rpm:?--rpm is required}" "${version:?--version is required}"
[ -s "$deb" ] || { echo "linux-package-smoke.sh: missing $deb" >&2; exit 1; }
[ -s "$rpm" ] || { echo "linux-package-smoke.sh: missing $rpm" >&2; exit 1; }

deb_abs=$(realpath "$deb")
rpm_abs=$(realpath "$rpm")

case "$arch" in
  x86_64) expected_deb_arch=amd64 ;;
  aarch64) expected_deb_arch=arm64 ;;
  *) echo "linux-package-smoke.sh: unsupported arch $arch" >&2; exit 64 ;;
esac

echo "==> Inspecting .deb metadata and contents"
dpkg-deb -I "$deb_abs"
deb_contents=$(dpkg-deb -c "$deb_abs")
[ "$(dpkg-deb -f "$deb_abs" Package)" = "river-pilot" ]
[ "$(dpkg-deb -f "$deb_abs" Architecture)" = "$expected_deb_arch" ]
for path in \
  ./usr/lib/river-pilot/river-pilot \
  ./usr/lib/river-pilot/river-pilot-installer \
  ./usr/lib/river-pilot/river-pilot-window \
  ./usr/lib/river-pilot/bundle.json \
  ./usr/lib/river-pilot/THIRD-PARTY-NOTICES.txt \
  ./usr/lib/river-pilot/daemon/linux-x86_64/river-pilot-daemon \
  ./usr/lib/river-pilot/daemon/linux-aarch64/river-pilot-daemon \
  ./usr/bin/river-pilot \
  ./usr/share/applications/ai.river.pilot.desktop \
  ./usr/share/metainfo/ai.river.pilot.metainfo.xml \
  ./usr/share/icons/hicolor/256x256/apps/ai.river.pilot.png \
  ./usr/share/icons/hicolor/scalable/apps/ai.river.pilot.svg; do
  grep -qF "$path" <<< "$deb_contents" || {
    echo "linux-package-smoke.sh: $deb_abs is missing $path" >&2
    exit 1
  }
done

echo "==> Installing .deb on host"
cleanup_deb() {
  sudo apt-get remove -y river-pilot > /dev/null 2>&1 || true
}
trap cleanup_deb EXIT

sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends "$deb_abs"

if command -v desktop-file-validate > /dev/null 2>&1; then
  desktop-file-validate /usr/share/applications/ai.river.pilot.desktop
fi
if command -v appstreamcli > /dev/null 2>&1; then
  appstreamcli validate --no-net /usr/share/metainfo/ai.river.pilot.metainfo.xml
fi

jq -e '.CFBundleIdentifier == "ai.river.pilot" and .RiverPilotPackageManager == "deb"' \
  /usr/lib/river-pilot/bundle.json > /dev/null
[ -s /usr/lib/river-pilot/THIRD-PARTY-NOTICES.txt ]
[ -x /usr/lib/river-pilot/daemon/linux-x86_64/river-pilot-daemon ]
[ -x /usr/lib/river-pilot/daemon/linux-aarch64/river-pilot-daemon ]

echo "==> Auditing ELF NEEDED libraries and glibc <= 2.35 floor"
readelf -d /usr/lib/river-pilot/river-pilot | grep NEEDED || true
for bin in /usr/lib/river-pilot/river-pilot /usr/lib/river-pilot/river-pilot-installer; do
  bad=$(readelf -V "$bin" \
    | grep -oE 'GLIBC_[0-9]+\.[0-9]+' \
    | sort -u \
    | awk -F'[_.]' '($2 > 2) || ($2 == 2 && $3 > 35) { print }')
  if [ -n "$bad" ]; then
    echo "linux-package-smoke.sh: $bin requires glibc newer than 2.35: $bad" >&2
    exit 1
  fi
done

/usr/bin/river-pilot --river-pilot-launch-check

tmp_home=$(mktemp -d)
trap 'rm -rf "$tmp_home"; cleanup_deb' EXIT
if HOME="$tmp_home" /usr/lib/river-pilot/river-pilot-installer adopt \
    --app /usr/lib/river-pilot --version "$version" > "$tmp_home/adopt.out" 2>&1; then
  echo "linux-package-smoke.sh: adopt unexpectedly succeeded on deb-managed install" >&2
  cat "$tmp_home/adopt.out" >&2
  exit 1
fi
grep -qF "system package manager (deb)" "$tmp_home/adopt.out" || {
  echo "linux-package-smoke.sh: unexpected adopt error:" >&2
  cat "$tmp_home/adopt.out" >&2
  exit 1
}
[ ! -e "$tmp_home/.local/state/river-pilot" ] || {
  echo "linux-package-smoke.sh: adopt wrote state for deb-managed install" >&2
  exit 1
}

echo "==> Removing .deb from host"
sudo apt-get remove -y river-pilot
[ ! -e /usr/lib/river-pilot/river-pilot ]
[ ! -e /usr/bin/river-pilot ]
trap 'rm -rf "$tmp_home"' EXIT

if [ "$skip_docker" = true ]; then
  echo "Skipping Docker RPM smoke tests (--skip-docker)"
  exit 0
fi

rpm_dir=$(dirname "$rpm_abs")
rpm_name=$(basename "$rpm_abs")

smoke_rpm_container() {
  local image=$1 enable_epel=$2
  echo "==> Smoke-testing .rpm in $image"
  docker run --rm \
    -v "$rpm_dir:/pkg:ro" \
    -e RPM_FILE="/pkg/$rpm_name" \
    -e VERSION="$version" \
    -e EXPECTED_ARCH="$arch" \
    -e ENABLE_EPEL="$enable_epel" \
    "$image" \
    bash -euo pipefail -c '
      if [ "$ENABLE_EPEL" = true ]; then
        dnf install -y dnf-plugins-core epel-release
        dnf config-manager --set-enabled crb
      fi
      rpm -qpi "$RPM_FILE"
      [ "$(rpm -qp --qf "%{ARCH}\n" "$RPM_FILE")" = "$EXPECTED_ARCH" ]
      dnf install -y --setopt=install_weak_deps=False "$RPM_FILE"
      grep -qF "\"RiverPilotPackageManager\": \"rpm\"" /usr/lib/river-pilot/bundle.json
      [ -s /usr/share/metainfo/ai.river.pilot.metainfo.xml ]
      /usr/bin/river-pilot --river-pilot-launch-check
      tmp_home=$(mktemp -d)
      if HOME="$tmp_home" /usr/lib/river-pilot/river-pilot-installer adopt \
          --app /usr/lib/river-pilot --version "$VERSION" > "$tmp_home/adopt.out" 2>&1; then
        echo "adopt unexpectedly succeeded on rpm-managed install" >&2
        cat "$tmp_home/adopt.out" >&2
        exit 1
      fi
      grep -qF "system package manager (rpm)" "$tmp_home/adopt.out"
      [ ! -e "$tmp_home/.local/state/river-pilot" ]
      dnf remove -y river-pilot
      [ ! -e /usr/lib/river-pilot/river-pilot ]
      [ ! -e /usr/bin/river-pilot ]
    '
}

smoke_rpm_container "$fedora_image" false
smoke_rpm_container "$el10_image" true

echo "Linux .deb and .rpm smoke tests passed ($arch)"
