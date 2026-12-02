#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
# The compiler finds the standard library from the repository root.
cd "$root"
ui="$root/packages/ui"
hl="$("$root/scripts/hashlink-path.sh")/hl"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/haxeon-ui-component-model.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
compiler=${HAXEON_COMPILER_HL:-$("$root/scripts/haxeon" dev tool-path compiler.tools.HaxeonCompiler)}
cat > "$tmp/memory.json" <<'JSON'
{"name":"nativekit-haxeon-linear-memory","version":1,"address_model":"wasm32","page_size":65536,"host_base":0,"host_limit":134217728,"guest_base":134217728,"guest_limit":268435456,"memory_size":268435456}
JSON
native=${NATIVEKIT_BUILD_DIR:-"$root/out/packages/ui/native"}
cmake --build "$native" --target nativekit_ui
export LD_LIBRARY_PATH="$native:$native/nativekit:$native/nativekit/modules/gpu:$root/out:$("$root/scripts/hashlink-path.sh")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fixtures=("$@")
if [[ ${#fixtures[@]} == 0 ]]; then
  fixtures=(UiEventPhaseMain KeyValueMain RetainedClaimMain ScopeResourceIdMain WidgetIdCacheMain RetainedWidgetIdMain InteractionStateStoreMain ScopeInstanceLifetimeMain ScopeRootStateMain ScopeIncomingInteractionMain RoutingStateMain SelectionFocusMain MenuMeasurementMain IdSetMain StateStoreFlatMain ScopeRootBoundaryMain RenderScopeMain TrackedScopeMain EqualInputsMain BoundTextMain BoundTextFailureMain BindingLifetimeMain TextIconMain IconButtonMain ButtonMain ScopeInputsMain FocusCaptureMain FocusDispatchAllocations)
fi
for fixture in "${fixtures[@]}"; do
  for inline in 0 1; do
    for target in hl wasm32 wasm-gc; do
        options=()
        if [[ $target != hl ]]; then
            options=(--target="$target" --wasm-import-memory --wasm-memory-contract="$tmp/memory.json")
        fi
        census_class=""
        case "$fixture" in
            FocusDispatchAllocations) census_class=FocusDispatchCensus ;;
            WidgetIdCacheMain) census_class=WidgetIdCacheCensus ;;
            InteractionStateStoreMain) census_class=InteractionStateStoreMain ;;
            RetainedWidgetIdMain) census_class=RetainedWidgetIdMain ;;
            RetainedClaimMain) census_class=RetainedClaimMain ;;
            KeyValueMain) census_class=KeyValueMain ;;
        esac
        if [[ -n $census_class && $target != hl ]]; then
            options+=("--export=$census_class.prepare" "--export=$census_class.perform")
            if [[ $target == wasm32 ]]; then options+=(--wasm-memory-stats);
            else options+=(--wasm-gc-allocation-count); fi
        fi
        artifact="$tmp/$inline-$target"
        if ! "$hl" "$compiler" $( ((inline)) || echo --no-inline ) "${options[@]}" --output="$artifact" \
                --entry=${fixture} --root="$ui/tests/haxeon" --root="$ui/tests/support" --root="${HAXEON_UI_SOURCE:-"$ui/src"}" \
                --root="$root/packages/editor/src" --root="$root/packages/platform/src" \
                --ffi-interface="$root/packages/platform/bindings/nativekit.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit.hxmap" \
                --ffi-interface="$root/packages/platform/bindings/nativekit-net.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit-net.hxmap" \
                --ffi-interface="$ui/bindings/nativekit-ui.hxi" --ffi-projection="$ui/bindings/nativekit-ui.hxmap" \
                "$ui/tests/haxeon/${fixture}.hx" > "$tmp/compile.log" 2>&1; then
            cat "$tmp/compile.log" >&2
            exit 1
        fi
        if [[ $target == hl ]]; then
            set +e
            "$hl" "$artifact"
            status=$?
            set -e
            if [[ $status != 42 ]]; then echo "FAIL: $target inline=$inline returned $status" >&2; exit 1; fi
        else
            node - "$artifact" "$target" "$inline" "$fixture" <<'JS'
const fs = require("fs");
(async () => {
  const [file, target, inline, fixture] = process.argv.slice(2);
  const module = new WebAssembly.Module(fs.readFileSync(file));
  const imports = {env: {memory: new WebAssembly.Memory({initial: 4096, maximum: 4096})}};
  class ExitSignal { constructor(code) { this.code = code; } }
  for (const entry of WebAssembly.Module.imports(module)) {
    if (entry.kind !== "function") continue;
    const group = imports[entry.module] ??= {};
    const mathName = entry.name.replace(/^__math_/, "");
    if (entry.module === "std" && entry.name === "sys_exit") {
      group[entry.name] = code => { throw new ExitSignal(code); };
    } else if ((entry.module === "std" && entry.name === "sys_time") ||
        (entry.module === "nativekit" && entry.name === "nk_time_seconds")) {
      group[entry.name] = () => 0;
    } else if (entry.module === "haxeon_runtime" && entry.name.startsWith("__math_") &&
        (mathName === "is_finite" || typeof Math[mathName] === "function")) {
      group[entry.name] = mathName === "is_finite" ? Number.isFinite : Math[mathName];
    } else {
      group[entry.name] = () => { throw new Error(`Unexpected host call: ${entry.module}.${entry.name}`); };
    }
  }
  const instance = await WebAssembly.instantiate(module, imports);
  let result;
  try { result = instance.exports.main(); }
  catch (error) { if (error instanceof ExitSignal) result = error.code; else throw error; }
  if (result !== 42) throw new Error(`${target} inline=${inline} returned ${result}`);
  if (fixture === "FocusDispatchAllocations" || fixture === "WidgetIdCacheMain" || fixture === "InteractionStateStoreMain" || fixture === "RetainedWidgetIdMain" || fixture === "RetainedClaimMain" || fixture === "KeyValueMain") {
    const exports = instance.exports;
    const census = fixture === "FocusDispatchAllocations" ? "FocusDispatchCensus" :
      fixture === "WidgetIdCacheMain" ? "WidgetIdCacheCensus" : fixture;
    const perIteration = fixture === "FocusDispatchAllocations" ? 6 : 1;
    exports[`${census}.prepare`]();
    exports[`${census}.perform`](8);
    const count = target === "wasm32" ? exports["haxeon.memory.allocation_count"] : exports.__allocation_count;
    for (const n of [8, 1024]) {
      const before = count();
      const delivered = exports[`${census}.perform`](n);
      const allocations = count() - before;
      if (delivered !== n * perIteration || allocations !== 0)
        throw new Error(`${fixture} ${target} inline=${inline}: delivered=${delivered}, allocations=${allocations}`);
      console.log(`PASS: ${fixture} on ${target}, inline=${inline}, n=${n}, allocations=0`);
    }
  }
})().catch(error => { console.error(error); process.exit(1); });
JS
        fi
        if [[ $fixture == KeyValueMain ]]; then
            negative_options=(--target="$target")
            if [[ $target != hl ]]; then
                negative_options+=(--wasm-import-memory --wasm-memory-contract="$tmp/memory.json")
            fi
            if "$hl" "$compiler" $( ((inline)) || echo --no-inline ) "${negative_options[@]}" --output="$tmp/invalid-$target" \
                    --entry=KeyScopeString --root="$ui/tests/haxeon/negative" --root="${HAXEON_UI_SOURCE:-"$ui/src"}" \
                    --root="$root/packages/editor/src" --root="$root/packages/platform/src" \
                    --ffi-interface="$root/packages/platform/bindings/nativekit.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit.hxmap" \
                    --ffi-interface="$root/packages/platform/bindings/nativekit-net.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit-net.hxmap" \
                    --ffi-interface="$ui/bindings/nativekit-ui.hxi" --ffi-projection="$ui/bindings/nativekit-ui.hxmap" \
                    "$ui/tests/haxeon/negative/KeyScopeString.hx" > "$tmp/invalid.log" 2>&1; then
                echo "FAIL: KeyScopeString accepted an unvalidated String on $target" >&2
                exit 1
            fi
            if ! rg -Fq 'E1009: Type mismatch for argument 1 to "haxeon.ui.core.KeyScope.child"' "$tmp/invalid.log"; then
                cat "$tmp/invalid.log" >&2
                exit 1
            fi
            echo "PASS: KeyScopeString rejects raw String on $target, inline=$inline"
        fi
        if [[ $fixture == UiEventPhaseMain ]]; then
            for invalid in UiEventPhaseAssignment UiEventPhaseRegistration; do
                if "$hl" "$compiler" $( ((inline)) || echo --no-inline ) "${options[@]}" --output="$tmp/invalid-$target" \
                    --entry="$invalid" --root="$ui/tests/haxeon/negative" --root="$ui/src" \
                    --root="$root/packages/editor/src" --root="$root/packages/platform/src" \
                    --ffi-interface="$root/packages/platform/bindings/nativekit.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit.hxmap" \
                    --ffi-interface="$root/packages/platform/bindings/nativekit-net.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit-net.hxmap" \
                    --ffi-interface="$ui/bindings/nativekit-ui.hxi" --ffi-projection="$ui/bindings/nativekit-ui.hxmap" \
                    "$ui/tests/haxeon/negative/$invalid.hx" > "$tmp/invalid.log" 2>&1; then
                    echo "FAIL: $invalid accepted a string phase on $target" >&2
                    exit 1
                fi
                if [[ $invalid == UiEventPhaseAssignment ]]; then
                    expected='E1002: Type mismatch for field "event.phase"'
                else
                    expected='E1009: Type mismatch for argument 3 to "haxeon.ui.core.RenderNode.on"'
                fi
                if ! rg -Fq "$expected" "$tmp/invalid.log"; then
                    cat "$tmp/invalid.log" >&2
                    exit 1
                fi
                echo "PASS: $invalid rejects string phase on $target, inline=$inline"
            done
        fi
        if [[ $fixture == ScopeResourceIdMain ]]; then
            for invalid in ScopeOwnerWidgetId ScopeOwnerInt WidgetStateScopeId; do
                if "$hl" "$compiler" $( ((inline)) || echo --no-inline ) "${options[@]}" --output="$tmp/invalid-$target" \
                    --entry="$invalid" --root="$ui/tests/haxeon/negative" --root="$ui/src" \
                    --root="$root/packages/editor/src" --root="$root/packages/platform/src" \
                    --ffi-interface="$root/packages/platform/bindings/nativekit.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit.hxmap" \
                    --ffi-interface="$root/packages/platform/bindings/nativekit-net.hxi" --ffi-projection="$root/packages/platform/bindings/nativekit-net.hxmap" \
                    --ffi-interface="$ui/bindings/nativekit-ui.hxi" --ffi-projection="$ui/bindings/nativekit-ui.hxmap" \
                    "$ui/tests/haxeon/negative/$invalid.hx" > "$tmp/invalid.log" 2>&1; then
                    echo "FAIL: $invalid mixed widget and scope IDs on $target" >&2
                    exit 1
                fi
                case "$invalid" in
                    ScopeOwnerWidgetId) method=scopeOwner ;;
                    ScopeOwnerInt) method=touchScope ;;
                    WidgetStateScopeId) method=contains ;;
                esac
                expected="E1009: Type mismatch for argument 1 to \"haxeon.ui.core.StateStore.$method\""
                if ! rg -Fq "$expected" "$tmp/invalid.log"; then
                    cat "$tmp/invalid.log" >&2
                    exit 1
                fi
                echo "PASS: $invalid rejects mixed resource IDs on $target, inline=$inline"
            done
        fi
        echo "PASS: $fixture on $target, inline=$inline"
    done
done
done
