#!/usr/bin/env bash
# The CLI's bytecode (haxeon-cli.hl) holds none of the compiler's pipeline: no function of compiler.ir, compiler.types.typing,
# compiler.semantic, compiler.query or compiler.compilation, nor one whose name mentions a type of theirs. The CLI's sources are
# loaded whole, so one import or mention reaching into the pipeline pulls in its module graph, and the VM compiles every function
# of the module at each start: one such edge once made the CLI 5.9 MB instead of 1.5 MB and a small project's cold build 23%
# slower (709752261). What needs the compiler runs it as a role of the compiler's program (HaxeonCli.runCompilerRole).
#
# It reads the function map the compiler writes beside the CLI it compiles in the native build (<output>.functions: index, tab,
# name), after checking that the published CLI is that build's.
set -euo pipefail
source "$(dirname "$0")/../../scripts/lib/env.sh"

build_dir=$("$haxeon_root/scripts/hashlink-path.sh" --build-dir)
staged="$build_dir/hashlink-staging/haxeon-cli/haxeon-cli.hl"
published="$("$haxeon_root/scripts/hashlink-path.sh")/haxeon-cli.hl"
if [[ ! -f $staged.functions || ! -f $published ]]; then
	echo "FAIL: no CLI built here ($staged.functions, $published); run scripts/build-native.sh first" >&2
	exit 1
fi
if ! cmp -s "$staged" "$published"; then
	echo "FAIL: the published CLI ($published) is not the one $build_dir compiled; run scripts/build-native.sh first" >&2
	exit 1
fi

# A package as a name's own, or inside a generic's or a helper's name (`$lambda:`, `Obj(...)`, `<...>`).
forbidden='(^|[^A-Za-z0-9_.])compiler\.(ir|types\.typing|semantic|query|compilation)\.'
offending=$(cut -f2 "$staged.functions" | grep -E "$forbidden" || true)
if [[ -n $offending ]]; then
	count=$(printf '%s\n' "$offending" | wc -l)
	echo "FAIL: haxeon-cli.hl holds $count functions of the compiler's pipeline, by what they name:" >&2
	printf '%s\n' "$offending" | grep -oE "$forbidden[A-Za-z0-9_]*" | sed -E 's/^[^c]*//' | sort | uniq -c | sort -rn | head -20 >&2
	echo "first of them:" >&2
	printf '%s\n' "$offending" | head -10 | sed 's/^/  /' >&2
	echo "FAIL: find the CLI module that imports or names one of these (or a module that does) and cut that edge;" \
		"run what needs the compiler as a role of its program (HaxeonCli.runCompilerRole)" >&2
	exit 1
fi
echo "PASS: haxeon-cli.hl ($(wc -l <"$staged.functions") functions) holds none of compiler.ir, compiler.types.typing," \
	"compiler.semantic, compiler.query or compiler.compilation"
