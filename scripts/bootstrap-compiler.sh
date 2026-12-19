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

work_dir="$root_dir/out/bootstrap"
mkdir -p "$work_dir"

sources_file="$work_dir/compiler-sources.txt"
(cd "$root_dir" && find src lib stdlib -name '*.hx' | LC_ALL=C sort) > "$sources_file"

if [[ -n "$seed_override" ]]; then
	seed_compiler="$seed_override"
else
	seed_path_file="$work_dir/stage0-path.txt"
	cmake -DSTAGE0_OUT="$seed_path_file" -P "$root_dir/cmake/haxeon-stage0.cmake"
	seed_compiler=$(tr -d '\r\n' < "$seed_path_file")
fi

if [[ ! -f "$seed_compiler" ]]; then
	echo "missing stage0 compiler: $seed_compiler" >&2
	exit 1
fi

compile_with() {
	local compiler_hl="$1"
	local output_hl="$2"
	echo "[bootstrap] $haxeon_hl $compiler_hl -> $output_hl"
	local err_log="$work_dir/compile-err.log"
	if (cd "$root_dir" && "$haxeon_hl" "$compiler_hl" \
		--output="$output_hl" \
		--build-mode=release \
		--entry=compiler.driver.CompilerMain \
		--compat=haxe \
		--root=src \
		--root=stdlib \
		--root=stdlib/compat \
		--sources-file="$sources_file") 2>"$err_log"; then
		cat "$err_log" >&2
		return 0
	fi
	if grep -q 'Unknown compiler option "--compat=haxe"' "$err_log"; then
		(cd "$root_dir" && "$haxeon_hl" "$compiler_hl" \
			--output="$output_hl" \
			--build-mode=release \
			--entry=compiler.driver.CompilerMain \
			--root=src \
			--root=stdlib \
			--root=stdlib/compat \
			--sources-file="$sources_file")
	else
		cat "$err_log" >&2
		return 1
	fi
}

checked="$root_dir/bootstrap/compiler.hl"

if [[ "$self_only" == "1" ]]; then
	self_out="$work_dir/compiler-self.hl"
	compile_with "$seed_compiler" "$self_out"
	if ! cmp -s "$seed_compiler" "$self_out" || ([[ -f "$seed_compiler.functions" ]] && ! cmp -s "$seed_compiler.functions" "$self_out.functions"); then
		echo "FAIL: self-hosted compiler output differs from stage0 seed ($seed_compiler)" >&2
		exit 1
	fi
	echo "PASS: checked-in compiler rebuilt itself identically"
	exit 0
fi

current="$seed_compiler"
converged=""
for stage in 1 2 3 4 5 6 7 8; do
	next="$work_dir/compiler-stage-$stage.hl"
	compile_with "$current" "$next"
	if cmp -s "$current" "$next" && { [[ ! -f "$current.functions" ]] || cmp -s "$current.functions" "$next.functions"; }; then
		converged="$next"
		if [[ "$current" != "$checked" ]]; then
			cp "$next" "$checked"
			if [[ -f "$next.functions" ]]; then
				cp "$next.functions" "$checked.functions"
			fi
		fi
		sha=$(sha256sum "$checked" | awk '{print $1}')
		commit=$(git -C "$root_dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")
		existing_url=""
		if [[ -f "$root_dir/bootstrap/stage0.txt" ]]; then
			existing_url=$(sed -n 's/^url=//p' "$root_dir/bootstrap/stage0.txt" | head -n 1)
		fi
		cat > "$root_dir/bootstrap/stage0.txt" <<EOF
# Pinned stage0 bootstrap compiler (ADR 0006).
# Refreshed by scripts/bootstrap-compiler.sh when updating bootstrap/compiler.hl.
# Set \`url=\` to a tagged release asset when removing bootstrap/compiler.hl from git.
sha256=$sha
commit=$commit
url=$existing_url
EOF
		echo "PASS: bootstrap stages converged after $stage self-host stages (sha256=${sha:0:12})"
		break
	fi
	current="$next"
done

if [[ -z "$converged" ]]; then
	echo "FAIL: bootstrap did not converge within 8 stages" >&2
	exit 1
fi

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
