#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$package_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
gpu_dir="$haxeon_dir/packages/gpu"
build_dir=${NATIVEKIT_BUILD_DIR:-"$nativekit_dir/build-gpu-release"}

cmake -S "$nativekit_dir" -B "$build_dir" -GNinja -DCMAKE_BUILD_TYPE=Release \
    -DNK_BUILD_GPU=ON -DNK_BUILD_TESTS=ON -DNK_BUILD_EXAMPLES=OFF
cmake --build "$build_dir" --target nativekit_gpu_benchmark

"$haxeon_dir/scripts/haxeon" ffi audit \
    --target=x86_64-linux-gnu \
    --target=x86_64-w64-windows-gnu \
    --target=x86_64-apple-darwin \
    --target=arm64-apple-darwin \
    --profile=portable-abi64 \
    --library=nativekit_gpu_benchmark \
    --interface=NativeKitGpuBenchmark \
    --include="$nativekit_dir/modules/gpu/bench" \
    --source-label=bench/benchmark_import.h \
    --output="$build_dir/nativekit-gpu-benchmark.hxi" \
    "$gpu_dir/bench/benchmark_import.h"

# `haxeon check` and `haxeon lint` read the copy kept beside the benchmark (bench/haxeon.toml).
if ! cmp -s "$gpu_dir/bench/nativekit-gpu-benchmark.hxi" "$build_dir/nativekit-gpu-benchmark.hxi"; then
    echo "benchmark: bench/nativekit-gpu-benchmark.hxi is stale; copy $build_dir/nativekit-gpu-benchmark.hxi over it" >&2
    exit 1
fi

"$haxeon_dir/scripts/build-native.sh" >/dev/null
hashlink_dir=$("$haxeon_dir/scripts/hashlink-path.sh")
compiler=${HAXEON_COMPILER_HL:-$("$haxeon_dir/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
library_path="$build_dir/modules/gpu:$haxeon_dir/out:$hashlink_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
(cd "$haxeon_dir" && LD_LIBRARY_PATH="$library_path" "$hashlink_dir/hl" "$compiler" \
    --output="$build_dir/nativekit-gpu-benchmark.hl" \
    --entry=Benchmark \
    --root="$gpu_dir/bench" \
    --ffi-interface="$build_dir/nativekit-gpu-benchmark.hxi" \
    "$gpu_dir/bench/Benchmark.hx")

set +e
(cd "$haxeon_dir/out" && \
    LD_LIBRARY_PATH="$library_path" "$hashlink_dir/hl" "$build_dir/nativekit-gpu-benchmark.hl")
status=$?
set -e
if [[ $status -ne 42 ]]; then
    echo "benchmark: returned $status, expected 42" >&2
    exit 1
fi
