#!/usr/bin/env bash
# Runs the GPU package's examples for 120 frames each; each must present them and exit successfully. The GPU basics
# guide's projects run with the guide test.
set -euo pipefail

if [[ $(uname -s) == Linux && -z ${DISPLAY:-} ]]; then
    exec xvfb-run -a bash "$0" "$@"
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
for example in circuit-run; do
    scripts/haxeon run --project "packages/gpu/examples/$example/haxeon.json" -- --frames=120
    echo "PASS: $example presented 120 frames"
done
