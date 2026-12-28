#!/usr/bin/env bash
# Self-hosts the Haxeon compiler directly on out/sdk/bin/hl from the pinned stage0 seed (no stock Haxe required):
#
#   scripts/bootstrap-compiler.sh                       converge to fixed point and refresh bootstrap/compiler.hl + stage0.txt
#   scripts/bootstrap-compiler.sh --self                verify bootstrap/compiler.hl rebuilds itself byte-for-byte
#   scripts/bootstrap-compiler.sh --seed=PATH           bootstrap starting from an explicit stage0 seed (e.g. recovery)
#   scripts/bootstrap-compiler.sh --c-bootstrap FILE    also emit a portable C11 (--target=hlc) bootstrap tarball at FILE
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/.." && pwd)
source "$root_dir/scripts/lib/env.sh"

self_only=0
seed_override=""
c_bootstrap_out=""

while [[ $# -gt 0 ]]; do
	case "$1" in
		--self)
			self_only=1
			shift
			;;
		--seed=*)
			seed_override="${1#--seed=}"
			shift
			;;
		--c-bootstrap)
			if [[ $# -lt 2 ]]; then
				echo "usage: $0 [--self] [--seed=PATH] [--c-bootstrap OUT.tar.xz]" >&2
				exit 2
			fi
			c_bootstrap_out="$2"
			shift 2
			;;
		--c-bootstrap=*)
			c_bootstrap_out="${1#--c-bootstrap=}"
			shift
			;;
		*)
			echo "usage: $0 [--self] [--seed=PATH] [--c-bootstrap OUT.tar.xz]" >&2
			exit 2
			;;
	esac
done

haxeon_require_hashlink
haxeon_export_library_path

# The stages are CMake's, shared with `haxeon dev bootstrap`; this script runs before that command can be built.
bootstrap=(cmake -DHL="$haxeon_hl")
if [[ "$self_only" == "1" ]]; then
	bootstrap+=(-DSELF=ON)
fi
if [[ -n "$seed_override" ]]; then
	bootstrap+=(-DSEED="$seed_override")
fi
"${bootstrap[@]}" -P "$root_dir/cmake/haxeon-bootstrap.cmake"
if [[ "$self_only" == "1" ]]; then
	exit 0
fi

work_dir="$root_dir/out/bootstrap"
sources_file="$work_dir/compiler-sources.txt"
checked="$root_dir/bootstrap/compiler.hl"

if [[ -n "$c_bootstrap_out" ]]; then
	c_stage="$work_dir/c-bootstrap/haxeon-compiler"
	rm -rf "$work_dir/c-bootstrap"
	mkdir -p "$work_dir/c-bootstrap"
	echo "[bootstrap] emitting portable C11 bootstrap sources -> $c_stage.c"
	(cd "$root_dir" && "$haxeon_hl" "$checked" \
		--target=hlc \
		--build-mode=release \
		--entry=compiler.driver.CompilerMain \
		--compat=haxe \
		--root=src \
		--root=stdlib \
		--root=stdlib/compat \
		--sources-file="$sources_file" \
		--output="$c_stage")
	mkdir -p "$(dirname "$c_bootstrap_out")"
	tar -cJf "$c_bootstrap_out" -C "$work_dir/c-bootstrap" haxeon-compiler.c
	echo "PASS: wrote portable C bootstrap tarball -> $c_bootstrap_out"
fi
