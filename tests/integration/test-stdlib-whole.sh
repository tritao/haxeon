#!/usr/bin/env bash
# The standard library typed whole (docs/design/DEMAND_TYPING.md, Check whole): a build types a library's body only when
# the program reaches it, so a body no test reaches has its errors reported here. Every `std` module and every root
# module of the prelude is a root, typed with all its bodies, on HashLink.
set -euo pipefail
repo_dir=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo_dir"
compiler=${HAXEON_COMPILER_HL:-$(scripts/haxeon dev tool-path compiler.tools.HaxeonCompiler)}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mapfile -t sources < <(find stdlib/std -name '*.hx' | sort; printf '%s\n' stdlib/Exception.hx stdlib/ValueException.hx \
	stdlib/Result.hx stdlib/Disposable.hx)
scripts/hashlink-launch.sh hl "$compiler" --verbosity=quiet --no-output --root=stdlib --api-json="$work/std.json" \
	"${sources[@]}"
echo "PASS: the standard library's ${#sources[@]} std and prelude modules type whole"
