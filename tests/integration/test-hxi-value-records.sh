#!/usr/bin/env bash
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root_dir"

"$root_dir/scripts/haxeon" dev run --cp tests --cp tests/compiler HxiAbiMain
"$root_dir/scripts/haxeon" dev run --cp tests/compiler HxiParserMain

probe="$root_dir/tests/native/hxi_value_records_abi.c"
clang -std=c11 -Wall -Wextra -Werror -fsyntax-only "$probe"
clang --target=x86_64-pc-windows-msvc -std=c11 -ffreestanding -fsyntax-only "$probe"
clang --target=aarch64-linux-android21 -std=c11 -ffreestanding -fsyntax-only "$probe"

clang --target=wasm32-unknown-unknown -std=c11 -ffreestanding -fsyntax-only "$probe"
echo "PASS: HXI fixed-layout value records cover Linux, Windows, Android, and Wasm ABIs"
