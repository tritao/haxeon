#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$repo_dir"
"$repo_dir/scripts/haxeon" dev run --cp tests --cp tests/tooling DebugMetadataMain
