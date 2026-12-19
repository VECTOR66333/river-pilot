#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/env.sh

if [[ $# -lt 1 || $# -gt 3 ]]; then
    echo 'usage: scripts/lab-capture.sh OUTPUT [smoke|baseline|extras|all|ID,...|GROUP] [reference|light|dark|large|wide|compact|stress|sweep]' >&2
    exit 2
fi
revision=$(git rev-parse --short=12 HEAD)
if [[ -n $(git status --porcelain -- .) ]]; then revision+=-dirty; fi
args=()
if [[ -n ${RIVER_PILOT_RUST_LIBRARIES:-} ]]; then
    args+=("-PriverPilot.rustLibrariesDir=$RIVER_PILOT_RUST_LIBRARIES")
fi
./gradlew --console=plain ${args[@]+"${args[@]}"} :app:testLabUnitTest --tests ai.river.pilot.lab.LabCaptureTest \
    "-Plab.output=$1" "-Plab.select=${2:-smoke}" "-Plab.preset=${3:-reference}" "-Plab.revision=$revision"
test -s "$1/manifest.json"
