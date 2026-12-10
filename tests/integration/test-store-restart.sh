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
compiler=${HAXEON_COMPILER_HL:-$("$haxeon_root/scripts/haxeon" dev tool-path compiler.tools.HaxeonCompiler)}
mode=$("$haxeon_root/scripts/haxeon" dev tool-build-mode)
roots=(src lib/portable stdlib)
(cd "$haxeon_root" && find "${roots[@]}" -name '*.hx' | LC_ALL=C sort) > "$work/sources.txt"

store=$work/store
build() {
	local run=$1
	shift
	if ! (cd "$haxeon_root" && "$("$haxeon_root/scripts/hashlink-path.sh")/hl" "$compiler" "--build-mode=$mode" \
		--entry=tools.CompilerExecutable "${roots[@]/#/--root=}" "--sources-file=$work/sources.txt" \
		"--query-store=$store" --verbosity=diagnostic "--output=$work/$run.hl" "$@") > "$work/$run.log" 2>&1; then
		tail -n 40 "$work/$run.log" >&2
		echo "FAIL: the $run build of the compiler's own sources with a query store failed" >&2
		exit 1
	fi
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
if ! cmp -s "$work/cold.hl" "$work/restart.hl"; then
	echo "FAIL: the restarted build wrote other bytes than the cold build" >&2
	exit 1
fi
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
if ! grep -q 'reused: stored result' "$work/restart.log" || ! cmp -s "$work/cold.hl" "$work/restart.hl"; then
	echo "FAIL: the same build after the restart was not answered by the stored result, or changed the output" >&2
	exit 1
fi
# Without the reuse checks a settled restart parses 0 modules and decodes 0 stored bodies (ADR 0025 decision 9, C1/F5.2).
still_decoding=()
store=$work/plain-store
build plain-cold
build plain-restart
if ! cmp -s "$work/plain-cold.hl" "$work/plain-restart.hl"; then
	echo "FAIL: the restarted build without the reuse checks wrote other bytes than its cold build" >&2
	exit 1
fi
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
echo "PASS: a restart from the query store moves no fact, types no function, makes nothing in the IR stages and writes the cold build's bytes, and the same build again is answered by the store; without the reuse checks it parsed $plain_parsed modules, encoded $plain_sections sections, and decoded $plain stored bodies${readers:+ ($readers)} ($((SECONDS - started)) s)"
