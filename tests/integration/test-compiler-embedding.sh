#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"
# The physical path: the build records the sources it read by theirs (macOS's temporary directory is behind a symlink).
project_dir=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/haxeon-embedding.XXXXXX")" && pwd -P)
trap 'rm -rf -- "$project_dir"' EXIT
mkdir -p "$project_dir/src"
python3 - "$repo_dir" "$project_dir" <<'PY'
import json, sys
from pathlib import Path
repo, project = map(Path, sys.argv[1:])
embed_path = json.dumps(str(repo / "embed"))
(project / "haxeon.toml").write_text(
    'version = 1\nentry = "Main"\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n'
    '[package]\nname = "embedding-test"\n\n'
    f'[dependencies]\nhaxeon-compiler = {{ path = {embed_path} }}\n'
)
PY
cp "$repo_dir/tests/fixtures/self-hosting/Main.hx" "$project_dir/src/Main.hx"
HAXEON_SDK="${HAXEON_SDK:-$repo_dir/out/sdk}" HAXEON_COMPILER_SOURCE="$repo_dir/src" \
    haxeon_source_cli run --project "$project_dir/haxeon.toml" "$@" -- "$repo_dir/stdlib"

# The library must not bring its own command-line compiler entry into the consumer's inputs.
source_manifest="$project_dir/build/host/main.hl.sources.txt"
if rg -F -x -q "$repo_dir/src/compiler/driver/SimpleMain.hx" "$source_manifest"; then
    echo "compiler library must exclude its command-line entry from explicit consumer inputs" >&2
    exit 1
fi
rg -F -x -q "$project_dir/src/Main.hx" "$source_manifest"

# The same project built again with nothing changed, each time in a compile of its own, from the units the first build saved.
export HAXEON_COMPILER_SERVER=0 HAXEON_UNIT_CACHE="$project_dir/units"
for run in 1 2; do
    HAXEON_SDK="${HAXEON_SDK:-$repo_dir/out/sdk}" HAXEON_COMPILER_SOURCE="$repo_dir/src" \
        haxeon_source_cli build --compiler-only -v detailed --project "$project_dir/haxeon.toml" \
        --build-dir "$project_dir/again-$run" "$@" > "$project_dir/again-$run.log" 2>&1 || {
        tail -n 40 "$project_dir/again-$run.log" >&2
        echo "embedding build $run with a unit cache failed" >&2
        exit 1
    }
    if [[ $run != 1 ]]; then
        rg -q 'stored modules restored: [1-9]' "$project_dir/again-$run.log" || {
            echo "embedding build $run read no units" >&2
            exit 1
        }
        cmp "$project_dir/again-1/host/main.hl" "$project_dir/again-$run/host/main.hl"
    fi
done
