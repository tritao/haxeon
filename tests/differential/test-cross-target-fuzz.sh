#!/usr/bin/env bash
# Deterministic, seeded cross-target differential fuzzer: generates diverse strict-null-safe Haxeon programs
# (tests/differential/CrossTargetFuzzMain.hx), compiles and executes each on HL JIT, HLC (AOT C), and Wasm-GC
# across development and release build modes, and asserts identical stdout and exit codes across every combination.
#
#   tests/differential/test-cross-target-fuzz.sh [OPTIONS]
#
# Options (and environment overrides):
#   --seed N          Base PRNG seed (HAXEON_FUZZ_SEED, default 20260401)
#   --count K         Number of generated programs (HAXEON_FUZZ_COUNT, default 8; 24 on schedule/workflow_dispatch/HAXEON_CI_FULL=1)
#   --targets LIST    Comma-separated targets: hl,hlc,wasm-gc,wasm32 (HAXEON_FUZZ_TARGETS, default hl,hlc,wasm-gc)
#   --modes LIST      Comma-separated modes: dev,release (HAXEON_FUZZ_MODES, default dev,release)
#   --out-dir DIR     Working directory (HAXEON_FUZZ_OUTPUT_DIR, default $haxeon_suite_out/cross-target-fuzz)
#   --repro-dir DIR   Where failing repro .hx files are written (default <out-dir>/repros)
#   --jobs N          Parallel compile/build/run workers (TEST_JOBS, default 4)
#   -v, --verbose     Print per-case pass lines and timing details
set -euo pipefail

root_dir=$(cd "$(dirname "$0")/../.." && pwd)
source "$root_dir/scripts/lib/env.sh"
haxeon_require_hashlink
haxeon_export_library_path

seed=${HAXEON_FUZZ_SEED:-20260401}
default_count=8
if [[ ${HAXEON_CI_FULL:-0} == 1 || ${GITHUB_EVENT_NAME:-} == schedule || ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]]; then
	default_count=24
fi
count=${HAXEON_FUZZ_COUNT:-$default_count}
targets_csv=${HAXEON_FUZZ_TARGETS:-hl,hlc,wasm-gc}
modes_csv=${HAXEON_FUZZ_MODES:-dev,release}
out_dir=${HAXEON_FUZZ_OUTPUT_DIR:-$haxeon_suite_out/cross-target-fuzz}
repro_dir=
jobs=${TEST_JOBS:-4}
verbose=0

while (($# > 0)); do
	case $1 in
	--seed)
		seed=$2
		shift 2
		;;
	--seed=*)
		seed=${1#*=}
		shift
		;;
	--count)
		count=$2
		shift 2
		;;
	--count=*)
		count=${1#*=}
		shift
		;;
	--targets)
		targets_csv=$2
		shift 2
		;;
	--targets=*)
		targets_csv=${1#*=}
		shift
		;;
	--modes)
		modes_csv=$2
		shift 2
		;;
	--modes=*)
		modes_csv=${1#*=}
		shift
		;;
	--out-dir)
		out_dir=$2
		shift 2
		;;
	--out-dir=*)
		out_dir=${1#*=}
		shift
		;;
	--repro-dir)
		repro_dir=$2
		shift 2
		;;
	--repro-dir=*)
		repro_dir=${1#*=}
		shift
		;;
	--jobs)
		jobs=$2
		shift 2
		;;
	--jobs=*)
		jobs=${1#*=}
		shift
		;;
	-v | --verbose)
		verbose=1
		shift
		;;
	-h | --help)
		sed -n '2,/^set /{/^#/s/^# \{0,1\}//p;}' "$0"
		exit 0
		;;
	*)
		echo "Unknown option: $1" >&2
		exit 2
		;;
	esac
done

IFS=',' read -r -a targets <<< "$targets_csv"
IFS=',' read -r -a modes <<< "$modes_csv"

if ((${#targets[@]} == 0)); then
	echo "FAIL: --targets must name at least one target (hl, hlc, wasm-gc, wasm32)" >&2
	exit 2
fi
if ((${#modes[@]} == 0)); then
	echo "FAIL: --modes must name at least one mode (dev, release)" >&2
	exit 2
fi

need_hlc=0
need_wasm=0
for t in "${targets[@]}"; do
	case $t in
	hl) ;;
	hlc) need_hlc=1 ;;
	wasm-gc | wasm32) need_wasm=1 ;;
	*)
		echo "FAIL: unsupported target '$t' (expected hl, hlc, wasm-gc, wasm32)" >&2
		exit 2
		;;
	esac
done
for m in "${modes[@]}"; do
	case $m in
	dev | development | release) ;;
	*)
		echo "FAIL: unsupported mode '$m' (expected dev, release)" >&2
		exit 2
		;;
	esac
done

# Detect Wasm-GC runtime cleanly (Node.js 22+ with HaxeonWasmHost; also detect Wasmtime if installed).
wasm_runtime_desc="none"
if ((need_wasm)); then
	if ! command -v node > /dev/null 2>&1; then
		echo "FAIL: Node.js (>=22 with Wasm-GC support) is required to execute Wasm targets with stdout capture" >&2
		exit 1
	fi
	if ! node -e 'if (!WebAssembly.validate(Uint8Array.of(0,97,115,109,1,0,0,0,1,3,1,95,0))) process.exit(1);' 2> /dev/null; then
		echo "FAIL: installed node ($(node --version)) does not support Wasm-GC" >&2
		exit 1
	fi
	wasm_runtime_desc="node $(node --version)"
	bundled_wasmtime="$root_dir/.tools/wasmtime-47.0.0/wasmtime"
	wasmtime_bin=${WASMTIME:-$([[ -x $bundled_wasmtime ]] && echo "$bundled_wasmtime" || echo wasmtime)}
	have_wasmtime=0
	if command -v "$wasmtime_bin" > /dev/null 2>&1; then
		have_wasmtime=1
		wasm_runtime_desc="$wasm_runtime_desc + $("$wasmtime_bin" --version | awk '{print $1, $2}')"
	fi
fi

mkdir -p "$out_dir"
out_dir=$(cd "$out_dir" && pwd)
if [[ -z $repro_dir ]]; then
	repro_dir="$out_dir/repros"
fi
mkdir -p "$repro_dir"

source "$root_dir/scripts/lib/haxeon-compiler.sh"
haxeon_max_jobs=$jobs

sdk=${HAXEON_SDK:-$root_dir/out/sdk}
toolchain=${TOOLCHAIN:-}
ninja=ninja
for pinned in "$root_dir/.tools/ninja/ninja" "$root_dir/.tools/ninja/ninja.exe"; do
	if [[ -x $pinned ]]; then ninja=$pinned; fi
done
native_path() { if command -v cygpath > /dev/null; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }

limit=haxeon_timeout
if command -v timeout > /dev/null 2>&1; then limit=timeout; fi

started=$SECONDS
phase_started=$SECONDS
phase() {
	if ((verbose)); then
		echo "TIMING: cross-target fuzz $1: $((SECONDS - phase_started))s"
	fi
	phase_started=$SECONDS
}

# 1. Build and run the deterministic generator (tests/differential/CrossTargetFuzzMain.hx).
gen_hl="$out_dir/CrossTargetFuzzMain.hl"
cases_dir="$out_dir/cases"
rm -rf "$cases_dir"
mkdir -p "$cases_dir"

if ! haxeon_compile --target=hl --entry=CrossTargetFuzzMain --root=tests/differential --root=stdlib \
	--output="$gen_hl" tests/differential/CrossTargetFuzzMain.hx > "$out_dir/generator-compile.log" 2>&1; then
	cat "$out_dir/generator-compile.log" >&2
	echo "FAIL: CrossTargetFuzzMain.hx failed to compile" >&2
	exit 1
fi

if ! (cd "$root_dir" && "$haxeon_hl" "$gen_hl" --seed "$seed" --count "$count" --out-dir "$cases_dir") \
	> "$out_dir/generator-run.log" 2>&1; then
	cat "$out_dir/generator-run.log" >&2
	echo "FAIL: CrossTargetFuzzMain failed to generate programs" >&2
	exit 1
fi
phase "generate $count programs"

case_names=()
case_seeds=()
case_indices=()
while IFS=$'\t' read -r c_name c_seed c_idx; do
	[[ -z $c_name ]] && continue
	case_names+=("$c_name")
	case_seeds+=("$c_seed")
	case_indices+=("$c_idx")
done < "$cases_dir/cases.tsv"

if ((${#case_names[@]} == 0)); then
	echo "FAIL: generator produced no cases" >&2
	exit 1
fi

# Normalize mode labels: dev -> development for compiler flags, short label kept as dev or release.
mode_label() {
	case $1 in
	dev | development) echo "dev" ;;
	release) echo "release" ;;
	esac
}
compiler_build_mode() {
	case $1 in
	dev | development) echo "development" ;;
	release) echo "release" ;;
	esac
}

combos=()
for m in "${modes[@]}"; do
	ml=$(mode_label "$m")
	for t in "${targets[@]}"; do
		combos+=("${t}:${ml}")
	done
done

# 2. Compile every generated program for every (target, mode) in batched compiler processes.
work_root="$out_dir/work"
rm -rf "$work_root"
mkdir -p "$work_root"
for c_name in "${case_names[@]}"; do
	mkdir -p "$work_root/$c_name"
done

for m in "${modes[@]}"; do
	ml=$(mode_label "$m")
	cbm=$(compiler_build_mode "$m")
	for t in "${targets[@]}"; do
		for c_name in "${case_names[@]}"; do
			src="$cases_dir/$c_name.hx"
			work="$work_root/$c_name"
			log="$work/compile-${t}-${ml}.log"
			args=(--entry="$c_name" --root="$cases_dir" --root=stdlib --build-mode="$cbm")
			case $t in
			hl)
				args+=(--target=hl --output="$work/${c_name}_${ml}.hl")
				;;
			hlc)
				if [[ $cbm != development ]]; then
					args+=(--inline-allocation)
				fi
				args+=(--target=hlc --output="$work/${c_name}_${ml}")
				;;
			wasm-gc)
				args+=(--target=wasm-gc --output="$work/${c_name}_${ml}.wasm")
				;;
			wasm32)
				args+=(--target=wasm32 --output="$work/${c_name}_${ml}_w32.wasm")
				;;
			esac
			args+=("$src")
			haxeon_compile_logged_async "$log" "${args[@]}"
		done
	done
done
haxeon_compile_wait 2> "$out_dir/compile-batch.log" || true
phase "Haxeon compiles (${#case_names[@]} cases x ${#combos[@]} target/mode pairs)"

# Check compilation results before building C binaries.
compile_failures=0
save_repro() {
	local c_name=$1 c_seed=$2 c_idx=$3
	local dest="$repro_dir/repro_seed_${c_seed}_case_${c_idx}.hx"
	cp "$cases_dir/$c_name.hx" "$dest"
	echo "Reproducing source saved to: $dest" >&2
	echo "1-command repro: bash tests/differential/test-cross-target-fuzz.sh --seed $c_seed --count 1 --targets $targets_csv --modes $modes_csv" >&2
}

for m in "${modes[@]}"; do
	ml=$(mode_label "$m")
	for t in "${targets[@]}"; do
		for idx in "${!case_names[@]}"; do
			c_name=${case_names[$idx]}
			c_seed=${case_seeds[$idx]}
			c_idx=${case_indices[$idx]}
			work="$work_root/$c_name"
			ok=1
			case $t in
			hl) [[ -f "$work/${c_name}_${ml}.hl" ]] || ok=0 ;;
			hlc) [[ -f "$work/${c_name}_${ml}.c/natives.txt" ]] || ok=0 ;;
			wasm-gc) [[ -f "$work/${c_name}_${ml}.wasm" ]] || ok=0 ;;
			wasm32) [[ -f "$work/${c_name}_${ml}_w32.wasm" ]] || ok=0 ;;
			esac
			if ((ok == 0)); then
				echo "FAIL: compile failed for $c_name (seed=$c_seed, case=$c_idx, target=$t, mode=$ml)" >&2
				cat "$work/compile-${t}-${ml}.log" >&2 || true
				save_repro "$c_name" "$c_seed" "$c_idx"
				compile_failures=$((compile_failures + 1))
			fi
		done
	done
done
if ((compile_failures > 0)); then
	echo "FAIL: $compile_failures compilation failure(s)" >&2
	exit 1
fi

# 3. Build all HLC C executables per mode in one CMake + Ninja invocation (reusing tests/aot/CMakeLists.txt).
if ((need_hlc)); then
	for m in "${modes[@]}"; do
		ml=$(mode_label "$m")
		cbm=$(compiler_build_mode "$m")
		dev_flag=$([[ $cbm == development ]] && echo ON || echo OFF)
		plist="$out_dir/hlc-programs-${ml}.list"
		: > "$plist"
		for c_name in "${case_names[@]}"; do
			echo "${c_name}_${ml}|$(native_path "$work_root/$c_name")" >> "$plist"
		done
		c_build="$out_dir/c-build-${ml}"
		rm -rf "$c_build"
		if ! cmake -S "$root_dir/tests/aot" -B "$c_build" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" \
			-DHaxeon_DIR="$sdk/cmake" -DPROGRAMS="$(native_path "$plist")" -DDEVELOPMENT="$dev_flag" \
			${toolchain:+-DCMAKE_C_COMPILER="$toolchain"} > "$out_dir/c-build-${ml}.log" 2>&1; then
			tail -n 40 "$out_dir/c-build-${ml}.log" >&2
			echo "FAIL: CMake configure failed for HLC ($ml)" >&2
			exit 1
		fi
		if ! "$ninja" -C "$c_build" -j "$jobs" >> "$out_dir/c-build-${ml}.log" 2>&1; then
			tail -n 60 "$out_dir/c-build-${ml}.log" >&2
			echo "FAIL: Ninja C build failed for HLC ($ml)" >&2
			exit 1
		fi
	done
	phase "HLC C builds"
fi

# 4. Execute HL and HLC binaries in parallel, and Wasm-GC / Wasm32 modules via Node + HaxeonWasmHost.
run_native_case() {
	local c_name=$1
	local work="$work_root/$c_name"
	local m ml t status
	for m in "${modes[@]}"; do
		ml=$(mode_label "$m")
		for t in "${targets[@]}"; do
			case $t in
			hl)
				status=0
				(cd "$root_dir" && "$limit" 30 "$haxeon_hl" "$work/${c_name}_${ml}.hl" \
					> "$work/hl-${ml}.out" 2> "$work/hl-${ml}.err") || status=$?
				echo "$status" > "$work/hl-${ml}.exit"
				;;
			hlc)
				status=0
				(
					cd "$root_dir"
					if [[ $ml == dev ]]; then export HAXEON_AOT_CHECK_LAYOUTS=1; else unset HAXEON_AOT_CHECK_LAYOUTS; fi
					"$limit" 30 "$work/${c_name}_${ml}" \
						> "$work/hlc-${ml}.out" 2> "$work/hlc-${ml}.err"
				) || status=$?
				echo "$status" > "$work/hlc-${ml}.exit"
				;;
			esac
		done
	done
}

# Run native targets (HL, HLC) across cases with bounded worker parallelism.
active_jobs=0
for c_name in "${case_names[@]}"; do
	run_native_case "$c_name" &
	active_jobs=$((active_jobs + 1))
	if ((active_jobs >= jobs)); then
		wait
		active_jobs=0
	fi
done
wait
phase "HL/HLC executions"

if ((need_wasm)); then
	wasm_targets=()
	for t in "${targets[@]}"; do
		if [[ $t == wasm-gc || $t == wasm32 ]]; then
			wasm_targets+=("$t")
		fi
	done
	mode_labels=()
	for m in "${modes[@]}"; do
		mode_labels+=("$(mode_label "$m")")
	done
	node - "$root_dir" "$work_root" "$(IFS=,; echo "${wasm_targets[*]}")" "$(IFS=,; echo "${mode_labels[*]}")" "${case_names[@]}" <<'JS'
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const [rootDir, workRoot, wasmTargetsCsv, modesCsv, ...caseNames] = process.argv.slice(2);
const wasmTargets = wasmTargetsCsv.split(",").filter(Boolean);
const modeLabels = modesCsv.split(",").filter(Boolean);

const hostCode = fs.readFileSync(path.join(rootDir, "stdlib/runtime/wasm/haxeon-host.js"), "utf8");
const context = vm.createContext({
  WebAssembly,
  TextDecoder,
  TextEncoder,
  Uint8Array,
  DataView,
  Date,
  performance,
  console,
  setTimeout,
  clearTimeout,
  crypto: globalThis.crypto,
  Buffer
});
vm.runInContext(hostCode + "\nglobalThis.adapter = HaxeonWasmHost;", context);

(async () => {
  for (const caseName of caseNames) {
    const work = path.join(workRoot, caseName);
    for (const ml of modeLabels) {
      for (const target of wasmTargets) {
        const wasmFile = target === "wasm-gc"
          ? path.join(work, `${caseName}_${ml}.wasm`)
          : path.join(work, `${caseName}_${ml}_w32.wasm`);
        const outChunks = [];
        const errChunks = [];
        let exitCode = 0;
        try {
          const module = new WebAssembly.Module(fs.readFileSync(wasmFile));
          const guest = await context.adapter.instantiate(module, {
            write: bytes => outChunks.push(Buffer.from(bytes)),
            writeError: bytes => errChunks.push(Buffer.from(bytes))
          });
          try {
            const ret = guest.exports.main();
            exitCode = typeof ret === "number" ? (ret & 255) : 0;
          } catch (error) {
            if (error instanceof context.adapter.HaxeonExit) {
              exitCode = error.code & 255;
            } else if (error instanceof WebAssembly.Exception) {
              errChunks.push(Buffer.from(String(context.adapter.uncaughtText(guest.exports, error) ?? "Uncaught WebAssembly.Exception") + "\n"));
              exitCode = 1;
            } else {
              errChunks.push(Buffer.from(String(error.stack ?? error) + "\n"));
              exitCode = 1;
            }
          }
          guest.flush();
        } catch (error) {
          errChunks.push(Buffer.from(String(error.stack ?? error) + "\n"));
          exitCode = 1;
        }
        fs.writeFileSync(path.join(work, `${target}-${ml}.out`), Buffer.concat(outChunks));
        fs.writeFileSync(path.join(work, `${target}-${ml}.err`), Buffer.concat(errChunks));
        fs.writeFileSync(path.join(work, `${target}-${ml}.exit`), `${exitCode}\n`);
      }
    }
  }
})().catch(error => {
  console.error(error.stack ?? error);
  process.exitCode = 1;
});
JS
	phase "Wasm executions"
	if ((have_wasmtime)); then
		for idx in "${!case_names[@]}"; do
			c_name=${case_names[$idx]}
			c_seed=${case_seeds[$idx]}
			c_idx=${case_indices[$idx]}
			work="$work_root/$c_name"
			for ml in "${mode_labels[@]}"; do
				wasm_file="$work/${c_name}_${ml}.wasm"
				if [[ -f $wasm_file ]]; then
					if ! "$wasmtime_bin" compile -o "$work/${c_name}_${ml}.cwasm" "$wasm_file" \
						> "$work/wasmtime-validate-${ml}.log" 2>&1; then
						echo "FAIL: Wasmtime Wasm-GC validation failed for $c_name (seed=$c_seed, case=$c_idx, mode=$ml)" >&2
						cat "$work/wasmtime-validate-${ml}.log" >&2 || true
						save_repro "$c_name" "$c_seed" "$c_idx"
						exit 1
					fi
					rm -f "$work/${c_name}_${ml}.cwasm"
				fi
			done
		done
		phase "Wasmtime Wasm-GC validation"
	fi
fi

# 5. Differential oracle: assert exact identical stdout and exit code across all (target, mode) pairs.
baseline=${combos[0]}
base_t=${baseline%:*}
base_m=${baseline#*:}
passed=0
failed=0

for idx in "${!case_names[@]}"; do
	c_name=${case_names[$idx]}
	c_seed=${case_seeds[$idx]}
	c_idx=${case_indices[$idx]}
	work="$work_root/$c_name"
	base_exit=$(cat "$work/${base_t}-${base_m}.exit")
	base_out="$work/${base_t}-${base_m}.out"
	base_err="$work/${base_t}-${base_m}.err"
	case_failed=0

	if ! grep -q '^final:' "$base_out"; then
		echo "FAIL: $c_name (seed=$c_seed, case=$c_idx): baseline ${base_t}:${base_m} did not emit final checksum (exit=$base_exit)" >&2
		echo "--- baseline stdout ---" >&2
		cat "$base_out" >&2 || true
		echo "--- baseline stderr ---" >&2
		cat "$base_err" >&2 || true
		case_failed=1
	fi

	for combo in "${combos[@]:1}"; do
		t=${combo%:*}
		ml=${combo#*:}
		cur_exit=$(cat "$work/${t}-${ml}.exit")
		cur_out="$work/${t}-${ml}.out"
		cur_err="$work/${t}-${ml}.err"
		if [[ $cur_exit != "$base_exit" ]] || ! cmp -s "$base_out" "$cur_out"; then
			echo "================================================================================" >&2
			echo "DIVERGENCE: $c_name (seed=$c_seed, case=$c_idx)" >&2
			echo "  baseline ${base_t}:${base_m} -> exit $base_exit" >&2
			echo "  diverged ${t}:${ml} -> exit $cur_exit" >&2
			if ! cmp -s "$base_out" "$cur_out"; then
				echo "--- stdout diff (${base_t}:${base_m} vs ${t}:${ml}) ---" >&2
				diff -u "$base_out" "$cur_out" >&2 || true
			fi
			if [[ -s $base_err || -s $cur_err ]]; then
				echo "--- stderr (${base_t}:${base_m}) ---" >&2
				cat "$base_err" >&2 || true
				echo "--- stderr (${t}:${ml}) ---" >&2
				cat "$cur_err" >&2 || true
			fi
			case_failed=1
		fi
	done

	if ((case_failed)); then
		save_repro "$c_name" "$c_seed" "$c_idx"
		failed=$((failed + 1))
	else
		passed=$((passed + 1))
		if ((verbose)); then
			final_line=$(grep '^final:' "$base_out" | tail -n 1)
			echo "PASS: $c_name (seed=$c_seed, exit=$base_exit, $final_line) across ${combos[*]}"
		fi
	fi
done

elapsed=$((SECONDS - started))
if ((failed > 0)); then
	echo "FAIL: cross-target differential fuzzer found $failed divergence(s) in ${#case_names[@]} cases ($passed passed) in ${elapsed}s [targets=$targets_csv modes=$modes_csv seed=$seed wasm=$wasm_runtime_desc]" >&2
	exit 1
fi

echo "PASS: cross-target differential fuzzer verified $passed/${#case_names[@]} seeded programs across [${combos[*]}] (seed=$seed, wasm=$wasm_runtime_desc) in ${elapsed}s"
