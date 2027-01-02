#!/usr/bin/env bash
# The macOS side of the AOT stack traces (native/aot/hlc_stack.c), on Linux: LLVM builds macho-stack/fixture.c for macOS and its
# dSYM with dsymutil, hlc_stack.c reads them (macho-stack/harness.c), and the frames at every call of the fixture must be those
# llvm-symbolizer gives. On macOS itself the stack-trace programs of test-aot-programs.sh check this.
#   tests/aot/test-macho-stack.sh
# LLVM_BIN is where clang, ld64.lld, dsymutil, llvm-objdump and llvm-symbolizer are (default: the newest /usr/lib/llvm-*/bin);
# without them, or without the HashLink sources, the test is skipped.
set -euo pipefail
root_dir=$(cd "$(dirname "$0")/../.." && pwd)
llvm=${LLVM_BIN:-$(ls -d /usr/lib/llvm-*/bin 2> /dev/null | sort -V | tail -1)}
for tool in clang ld64.lld dsymutil llvm-objdump llvm-symbolizer; do
	if [[ ! -x $llvm/$tool ]]; then echo "SKIP: macho stack (no $tool)"; exit 0; fi
done
if [[ ! -f $root_dir/vendor/hashlink/src/hl.h ]]; then echo "SKIP: macho stack (no vendor/hashlink)"; exit 0; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root_dir/tests/aot/macho-stack/fixture.c" "$work"
cd "$work"

for arch in arm64 x86_64; do
	for dwarf in 4 5; do
		case_name="$arch, DWARF $dwarf"
		rm -rf fixture fixture.o fixture.dSYM
		"$llvm/clang" -target "$arch-apple-macos11" -O2 -gline-tables-only "-gdwarf-$dwarf" -fno-optimize-sibling-calls \
			-fno-stack-protector -c fixture.c -o fixture.o
		"$llvm/ld64.lld" -arch "$arch" -platform_version macos 11.0 11.0 -e _main -o fixture fixture.o
		"$llvm/dsymutil" fixture -o fixture.dSYM
		read -r start size < <("$llvm/llvm-objdump" --section-headers fixture | awk '$2 == "__hlc_text" { print $4, $3 }')
		# The section's bounds, as offsets from the header, which is where __TEXT starts (0x100000000).
		offset=$((16#$start - 16#100000000))
		gcc -std=gnu11 -O1 -g -Wall -Werror -Wno-unused-function -DHLC_TEST_MACHO \
			-I"$root_dir/tests/aot/macho-stack" -I"$root_dir/vendor/hashlink/src" -I"$root_dir/native/aot" \
			"$root_dir/tests/aot/macho-stack/harness.c" \
			"$root_dir/native/aot/hlc_stack.c" \
			"$root_dir/native/aot/hlc_stack_symbols.c" \
			"$root_dir/native/aot/hlc_stack_dwarf.c" \
			"$root_dir/native/aot/hlc_stack_unwind.c" \
			-o harness \
			"-Wl,--defsym=section\$start\$__TEXT\$__hlc_text=_mh_execute_header+$offset" \
			"-Wl,--defsym=section\$end\$__TEXT\$__hlc_text=_mh_execute_header+$((offset + 16#$size))"

		# Every call in the section: `bl` on arm64 (4 bytes), `callq` on x86-64 (5; the harness adds 4 to the address given).
		calls=()
		while read -r address; do
			if [[ $arch == x86_64 ]]; then address=$(printf '%x' $((16#$address + 1))); fi
			calls+=("$address")
		done < <("$llvm/llvm-objdump" -d --no-show-raw-insn --section=__hlc_text --section=__text fixture |
			awk '$2 == "bl" || $2 == "callq" { sub(/:$/, "", $1); print $1 }')
		((${#calls[@]} >= 6)) || { echo "FAIL: macho stack ($case_name): ${#calls[@]} calls found"; exit 1; }

		./harness "$work/fixture" "${calls[@]}" > actual
		: > expected
		for address in "${calls[@]}"; do
			# main is not generated code, which the reader leaves out.
			"$llvm/llvm-symbolizer" --obj=fixture.dSYM/Contents/Resources/DWARF/fixture --inlines --output-style=GNU \
				"0x$(printf '%x' $((16#$address + 3)))" |
				awk 'NR % 2 { name = $0; next } { n = split($0, part, "/"); sub(/ .*/, "", part[n]); out = out (out ? " < " : "") name " " part[n] }
					END { print (name == "main" ? "?" : out) }' >> expected
		done
		diff -u expected actual || { echo "FAIL: macho stack ($case_name)"; exit 1; }
		grep -q '^hx_throw\|^hx_check .*< hx_twice .*< hx_step ' actual ||
			{ echo "FAIL: macho stack ($case_name): no inlined chain"; cat actual; exit 1; }

		# A dSYM of another link names nothing.
		"$llvm/ld64.lld" -arch "$arch" -platform_version macos 11.0 12.0 -e _main -o other fixture.o
		cp other fixture
		if [[ $(./harness "$work/fixture" "${calls[0]}") != '?' ]]; then
			echo "FAIL: macho stack ($case_name): read a dSYM of another UUID"
			exit 1
		fi
		echo "ok macho stack ($case_name): ${#calls[@]} calls"
	done
done
