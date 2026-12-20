#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
source "$repo_dir/scripts/lib/env.sh"

# Preserve a real rustup toolchain when tests override HOME (e.g. HOME=/tmp/haxeon-home).
if [[ -z ${RUSTUP_HOME:-} ]] && ! cargo --version >/dev/null 2>&1; then
  real_home=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6 || true)
  if [[ -n $real_home && -d $real_home/.rustup ]]; then
    export RUSTUP_HOME="$real_home/.rustup"
  fi
fi

if ! command -v cargo >/dev/null 2>&1 || ! cargo --version >/dev/null 2>&1; then
  echo "SKIP: cargo toolchain is not available"
  exit 0
fi

example_dir="$repo_dir/docs/guides/examples/04-calling-c-and-cpp/rust-demo"
work=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-native-cargo.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

"$repo_dir/scripts/haxeon" run --quiet --project "$example_dir" >"$work/output.txt"
if ! diff -u "$example_dir/expected-output.txt" "$work/output.txt"; then
  echo "rust-demo output did not match expected-output.txt" >&2
  exit 1
fi

published="$example_dir/build/host/native/rust-demo/$(haxeon_shared_library rust_demo)"
if [[ ! -s $published ]]; then
  echo "expected published Cargo shared library at $published" >&2
  exit 1
fi

"$repo_dir/scripts/haxeon" build --verbosity=normal --project "$example_dir" >"$work/rebuild.log" 2>&1
if ! grep -q 'native-cargo-publish:rust-demo.*clean (fingerprint match)' "$work/rebuild.log" ||
    ! grep -q 'compile-project:rust-demo.*clean (fingerprint match)' "$work/rebuild.log"; then
  cat "$work/rebuild.log" >&2
  echo "expected incremental rebuild to hit cache for native-cargo-publish and compile-project" >&2
  exit 1
fi

echo "PASS: native Cargo cdylib builds, runs via HXI, publishes, and rebuilds incrementally"
