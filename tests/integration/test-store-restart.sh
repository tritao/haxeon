#!/usr/bin/env bash
# A compile restarted from its query store (ADR 0025) builds the compiler's own sources moving no declaration fact, typing no
# function again, restoring the modules the store holds and making nothing again in the IR stages, and writes the bytes the
# cold build wrote. The cold build writes the store; the restart, another process, loads it. Both run the reuse checks
# (--check-reuse), which make every reused result again and fail on a difference. A memo whose value or fact holds a number
# only one process gives (a function key, a version, a counter) does not hold after a restart, and its function is made again;
# a stored result that is not what the restarted process makes (a body that loads with other value ids) fails the checks. The
# byte-identical self-compile never restarts, and a small program reaches few of the stages.
set -euo pipefail
source "$(dirname "$0")/../../scripts/lib/env.sh"
haxeon_require_hashlink
haxeon_export_library_path

mkdir -p "$haxeon_suite_out"
work=$(mktemp -d "$haxeon_suite_out/store-restart.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
compiler=${HAXEON_COMPILER_HL:-$("$haxeon_root/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
mode=$("$haxeon_root/scripts/haxeon" dev tool-build-mode)
compiler_entry=cli.CompilerExecutable
roots=(src stdlib)
(cd "$haxeon_root" && find "${roots[@]}" -name '*.hx' | LC_ALL=C sort) > "$work/sources.txt"

store=$work/store
build() {
	local run=$1
	shift
	if ! (cd "$haxeon_root" && "$("$haxeon_root/scripts/hashlink-path.sh")/hl" "$compiler" "--build-mode=$mode" --compat=haxe \
		"--entry=$compiler_entry" "${roots[@]/#/--root=}" --root=stdlib/compat "${haxeon_package_arguments[@]}" "--sources-file=$work/sources.txt" \
		"--build-cache=$store" --verbosity=diagnostic "--output=$work/$run.hl" "$@") > "$work/$run.log" 2>&1; then
		tail -n 40 "$work/$run.log" >&2
		echo "FAIL: the $run build of the compiler's own sources with a query store failed" >&2
		exit 1
	fi
}

# The module can match even when a restart loses native aliases from the linked function map.
compare_outputs() {
	local suffix
	for suffix in .hl .hl.functions; do
		if ! cmp "$work/$1$suffix" "$work/$2$suffix"; then
			echo "FAIL: $2 did not reproduce $1$suffix" >&2
			exit 1
		fi
	done
}

started=$SECONDS
# Both with the reuse checks: they are part of the configuration a store is written for. The restart numbers every identity table
# otherwise than the cold build did (--shift-store-ids), so an id one process gave that the store holds names another entry.
build cold --check-reuse
build restart --check-reuse --shift-store-ids
rewrites=$(grep -o 'stage rewrites: [0-9]*' "$work/restart.log" | grep -o '[0-9]*$' || true)
if [[ $rewrites != 0 ]]; then
	echo "FAIL: the restarted build made ${rewrites:-an unknown number of} functions again in the IR stages, where it makes none" >&2
	exit 1
fi
# The facts keep the prints of every module's declarations: a restart compares its declarations with them and moves none.
moved=$(grep -o 'facts moved: [0-9]*' "$work/restart.log" | grep -o '[0-9]*$' || true)
if [[ $moved != 0 ]]; then
	echo "FAIL: the restarted build moved ${moved:-an unknown number of} declaration facts, where it moves none" >&2
	exit 1
fi
# The store keeps what typing made of each module, which a restart takes instead of typing it (`StoredModules`): it types no unit
# again, as nothing any read changed.
retyped=$(grep -o 'retyped functions: [0-9]*' "$work/restart.log" | grep -o '[0-9]*$' || true)
restored=$(grep -o 'stored modules restored: [0-9]*' "$work/restart.log" | grep -o '[0-9]*$' || true)
if [[ $retyped != 0 || ${restored:-0} == 0 ]]; then
	echo "FAIL: the restarted build typed ${retyped:-an unknown number of} functions again and restored ${restored:-no} modules, where it types none" >&2
	exit 1
fi
compare_outputs cold restart
# What the restart still does again, reported until the slices that store it make each 0 (ADR 0025, F3-F6): the modules it
# parses, and the stored bodies it decodes.
parsed=$(grep -o 'modules parsed: [0-9]*' "$work/restart.log" | grep -o '[0-9]*$' || true)
decoded=$(grep -o 'stored bodies decoded: [0-9]* of [0-9]*' "$work/restart.log" | sed 's/stored bodies decoded: //' || true)
if [[ -z $parsed || -z $decoded ]]; then
	echo "FAIL: the restarted build did not report the modules it parsed and the stored bodies it decoded" >&2
	exit 1
fi
# The store keeps the last build's result (`BuildResults`): the same build again is answered by it and writes nothing.
build restart --check-reuse
if ! grep -q 'reused: stored result' "$work/restart.log"; then
	echo "FAIL: the same build after the restart was not answered by the stored result" >&2
	exit 1
fi
compare_outputs cold restart
# Without the reuse checks a settled restart parses 0 modules and decodes 0 stored bodies (ADR 0025 decision 9, C1/F5.2),
# and a restarted 1-file body edit lazily parses only the edited module and its direct callees (ADR 0025, F5.3c).
still_decoding=()
# Keep the overlay at the module path the entry point resolves to.
entry_path=${compiler_entry//.//}.hx
overlay_entry="$work/overlay/$entry_path"
mkdir -p "$(dirname "$overlay_entry")"
cp "$haxeon_root/src/$entry_path" "$overlay_entry"
leaf_path=build/HashLinkPath.hx
overlay_leaf="$work/overlay/$leaf_path"
mkdir -p "$(dirname "$overlay_leaf")"
cp "$haxeon_root/src/$leaf_path" "$overlay_leaf"
awk -v entry="src/$entry_path" -v entry_repl="$overlay_entry" -v leaf="src/$leaf_path" -v leaf_repl="$overlay_leaf" \
	'$0 == entry { print entry_repl; next } $0 == leaf { print leaf_repl; next } { print }' \
	"$work/sources.txt" > "$work/plain-sources.txt"
plain_roots=("$work/overlay" "${roots[@]}")
build_plain() {
	local run=$1
	shift
	if ! (cd "$haxeon_root" && "$("$haxeon_root/scripts/hashlink-path.sh")/hl" "$compiler" "--build-mode=$mode" --compat=haxe \
		"--entry=$compiler_entry" "${plain_roots[@]/#/--root=}" --root=stdlib/compat "${haxeon_package_arguments[@]}" "--sources-file=$work/plain-sources.txt" \
		--verbosity=diagnostic "--output=$work/$run.hl" "$@") > "$work/$run.log" 2>&1; then
		tail -n 40 "$work/$run.log" >&2
		echo "FAIL: the $run build of the compiler's own sources failed" >&2
		exit 1
	fi
}
store=$work/plain-store
build_plain plain-cold "--build-cache=$store"
build_plain plain-restart "--build-cache=$store"
compare_outputs plain-cold plain-restart
plain=$(grep -o 'stored bodies decoded: [0-9]* of [0-9]*' "$work/plain-restart.log" | sed 's/stored bodies decoded: //' || true)
plain_parsed=$(grep -o 'modules parsed: [0-9]*' "$work/plain-restart.log" | grep -o '[0-9]*$' || true)
plain_sections=$(grep -o 'sections encoded: [0-9]* of [0-9]*' "$work/plain-restart.log" | sed 's/sections encoded: //' || true)
readers=$(grep -o 'stored bodies decoded: [0-9]* of [0-9]* \[[^]]*\]' "$work/plain-restart.log" | sed 's/.*\[//; s/\]$//' || true)
if [[ -z $plain || -z $plain_parsed || -z $plain_sections ]]; then
	echo "FAIL: the restarted build without the reuse checks did not report the modules it parsed, sections it encoded, and stored bodies it decoded" >&2
	exit 1
fi
if [[ $plain_parsed != 0 ]]; then
	echo "FAIL: the restarted build without the reuse checks parsed $plain_parsed modules, where it parses 0 (ADR 0025, F5.2)" >&2
	exit 1
fi
if [[ $plain_sections != "0 of "* ]]; then
	echo "FAIL: the restarted build without the reuse checks encoded $plain_sections sections, where it encodes 0 (ADR 0025, C3)" >&2
	exit 1
fi
for entry in ${readers//,/}; do
	name=${entry%=*}
	if [[ " ${still_decoding[*]} " != *" $name "* ]]; then
		echo "FAIL: $name decoded ${entry#*=} stored bodies in a restart without the reuse checks, where it reads what the store keeps ($readers)" >&2
		exit 1
	fi
done
# Restarted 1-file body edit regression gate (ADR 0025, F5.3c): must stay lazy, retype 1 function, and match cold output.
awk '{ if (!done && sub(/var arguments = Environment\.arguments\(\);/, "var arguments = Environment.arguments(); var _restartEditCheck = arguments.length;")) done = 1; print }' \
	"$overlay_entry" > "$overlay_entry.tmp"
if cmp -s "$overlay_entry" "$overlay_entry.tmp"; then
	echo "FAIL: the entry edit changed nothing in $entry_path" >&2
	exit 1
fi
mv "$overlay_entry.tmp" "$overlay_entry"
build_plain plain-edit-restart "--build-cache=$store"
build_plain plain-edit-cold
edit_retyped=$(grep -o 'retyped functions: [0-9]*' "$work/plain-edit-restart.log" | grep -o '[0-9]*$' || true)
edit_parsed=$(grep -o 'modules parsed: [0-9]*' "$work/plain-edit-restart.log" | grep -o '[0-9]*$' || true)
if [[ -z $edit_retyped || -z $edit_parsed ]]; then
	echo "FAIL: the restarted 1-file body edit did not report retyped functions and modules parsed" >&2
	exit 1
fi
if [[ $edit_retyped != 1 ]]; then
	echo "FAIL: the restarted 1-file body edit retyped $edit_retyped functions, where it retypes 1" >&2
	exit 1
fi
# The entry point is the worst case: it dispatches to every tool, a changed module is typed whole, and typing a call parses the
# callee's module for its signature (24 modules when this was written). The ceiling leaves room for more of them; parsing the
# program again is over a thousand.
edit_parse_ceiling=40
if (( edit_parsed > edit_parse_ceiling )); then
	echo "FAIL: the restarted 1-file body edit parsed $edit_parsed modules (ceiling $edit_parse_ceiling; ADR 0025, F5.3c)" >&2
	exit 1
fi
compare_outputs plain-edit-cold plain-edit-restart
# A body edit of a module others call types that body alone, though its functions have default arguments: a caller that omits
# one reads where the default is, not the file's text (20 functions and 77 modules when it read the text).
awk '{ if (!done && sub(/"\.exe"/, "\".EXE\"")) done = 1; print }' "$overlay_leaf" > "$overlay_leaf.tmp"
if cmp -s "$overlay_leaf" "$overlay_leaf.tmp"; then
	echo "FAIL: the leaf edit changed nothing in $leaf_path" >&2
	exit 1
fi
mv "$overlay_leaf.tmp" "$overlay_leaf"
build_plain plain-leaf-restart "--build-cache=$store"
build_plain plain-leaf-cold
leaf_retyped=$(grep -o 'retyped functions: [0-9]*' "$work/plain-leaf-restart.log" | grep -o '[0-9]*$' || true)
leaf_parsed=$(grep -o 'modules parsed: [0-9]*' "$work/plain-leaf-restart.log" | grep -o '[0-9]*$' || true)
if [[ $leaf_retyped != 1 ]]; then
	echo "FAIL: the restarted leaf body edit retyped ${leaf_retyped:-an unknown number of} functions, where it retypes 1" >&2
	exit 1
fi
leaf_parse_ceiling=10
if [[ -z $leaf_parsed ]] || (( leaf_parsed > leaf_parse_ceiling )); then
	echo "FAIL: the restarted leaf body edit parsed ${leaf_parsed:-an unknown number of} modules (ceiling $leaf_parse_ceiling)" >&2
	exit 1
fi
compare_outputs plain-leaf-cold plain-leaf-restart
echo "PASS: a restart from the query store moves no fact, types no function, makes nothing in the IR stages and writes the cold build's bytes, and the same build again is answered by the store; without the reuse checks it parsed $plain_parsed modules, encoded $plain_sections sections, and decoded $plain stored bodies${readers:+ ($readers)}; a restarted 1-file body edit retyped $edit_retyped function, parsed $edit_parsed modules, and matched cold output, as did a restarted leaf body edit that retyped $leaf_retyped function and parsed $leaf_parsed modules ($((SECONDS - started)) s)"
