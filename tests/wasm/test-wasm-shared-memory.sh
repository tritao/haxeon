#!/usr/bin/env bash
set -euo pipefail
root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root_dir"
hashlink_dir=$("$root_dir/scripts/hashlink-path.sh")
source "$root_dir/scripts/lib/env.sh"
build_dir=$(mktemp -d)
trap 'rm -rf -- "$build_dir"' EXIT
"$root_dir/scripts/haxeon" dev run --cp tests/compiler WasmSharedMemoryMain "$build_dir/shared.wasm" "$build_dir/unshared.wasm"
node - "$build_dir" <<'JS'
const fs=require('fs'),dir=process.argv[2];
const shared=new WebAssembly.Module(fs.readFileSync(dir+'/shared.wasm'));
const unshared=new WebAssembly.Module(fs.readFileSync(dir+'/unshared.wasm'));
new WebAssembly.Instance(shared,{env:{memory:new WebAssembly.Memory({initial:1,maximum:2,shared:true})}});
new WebAssembly.Instance(unshared,{env:{memory:new WebAssembly.Memory({initial:1,maximum:2})}});
for(const [module,memory] of [[shared,new WebAssembly.Memory({initial:1,maximum:2})],[shared,new WebAssembly.Memory({initial:1,maximum:3,shared:true})],[unshared,new WebAssembly.Memory({initial:1,maximum:2,shared:true})]]){
 let rejected=false;try{new WebAssembly.Instance(module,{env:{memory}})}catch(e){if(!(e instanceof WebAssembly.LinkError))throw e;rejected=true}
 if(!rejected)throw Error('Memory contract mismatch admitted');
}
console.log('PASS: shared/unshared imports and bounded memory link validation');
JS
compiler=${HAXEON_COMPILER_HL:-$("$root_dir/scripts/haxeon" dev tool-path compiler.driver.CompilerMain)}
cat > "$build_dir/contract.json" <<'JSON'
{"name":"nativekit-haxeon-linear-memory","version":1,"address_model":"wasm32","page_size":65536,"host_base":0,"host_limit":1048576,"guest_base":1048576,"guest_limit":4194304,"memory_size":4194304}
JSON
for target in wasm32 wasm-gc; do
  (
    cd "$root_dir"
    haxeon_export_library_path
    for fixture in wasm-host-shared-memory wasm-utf8-field; do
      source_dir=tests/programs
      [[ $fixture == wasm-utf8-field ]] && source_dir=tests/ffi
      exports=("--export=$fixture.callback")
      [[ $fixture == wasm-utf8-field ]] && exports=("--export=$fixture.copy" "--export=$fixture.verify")
      "$hashlink_dir/hl" "$compiler" \
        --target="$target" --entry="$fixture" --output="$build_dir/$fixture-$target.wasm" \
        --wasm-import-memory --wasm-shared-memory --wasm-memory-contract="$build_dir/contract.json" --wasm-legacy-exceptions \
        --root="$source_dir" "${exports[@]}" "$source_dir/$fixture.hx"
    done
  )
done
cat > "$build_dir/contract-v2.json" <<'JSON'
{"name":"nativekit-haxeon-linear-memory","version":2,"address_model":"wasm32","page_size":65536,"host_base":0,"host_limit":0,"guest_base":0,"guest_limit":0,"memory_size":4194304}
JSON
(
  cd "$root_dir"
  haxeon_export_library_path
  if "$hashlink_dir/hl" "$compiler" \
      --target=wasm32 --entry=wasm-host-shared-memory --output="$build_dir/rejected-v2-wasm32.wasm" \
      --wasm-import-memory --wasm-shared-memory --wasm-memory-contract="$build_dir/contract-v2.json" \
      --root=tests/programs tests/programs/wasm-host-shared-memory.hx 2>"$build_dir/v2-wasm32.err"; then
    echo "FAIL: wasm32 unexpectedly accepted a v2 host-managed memory contract" >&2
    exit 1
  fi
  for fixture in wasm-host-shared-memory wasm-utf8-field; do
    source_dir=tests/programs
    [[ $fixture == wasm-utf8-field ]] && source_dir=tests/ffi
    exports=("--export=$fixture.callback")
    [[ $fixture == wasm-utf8-field ]] && exports=("--export=$fixture.copy" "--export=$fixture.verify")
    "$hashlink_dir/hl" "$compiler" \
      --target=wasm-gc --entry="$fixture" --output="$build_dir/$fixture-wasm-gc-v2.wasm" \
      --wasm-import-memory --wasm-shared-memory --wasm-memory-contract="$build_dir/contract-v2.json" --wasm-legacy-exceptions \
      --root="$source_dir" "${exports[@]}" "$source_dir/$fixture.hx"
  done
)
node - "$root_dir" "$build_dir" <<'JS'
const fs=require('fs'),vm=require('vm'),[root,dir]=process.argv.slice(2);
vm.runInThisContext(fs.readFileSync(root+'/stdlib/runtime/wasm/haxeon-host.js','utf8'));
(async()=>{
 for(const target of ['wasm32','wasm-gc']) {
  const memory=new WebAssembly.Memory({initial:64,maximum:64,shared:true});
  const lines=[];let callbackResult=null;
  const {exports,unavailable}=await HaxeonWasmHost.instantiate(new WebAssembly.Module(fs.readFileSync(dir+'/wasm-host-shared-memory-'+target+'.wasm')),{memory,print:x=>lines.push(x),emscripten:{addFunction(fn,signature){if(signature!=='ii')throw Error(signature);callbackResult=fn(7);return 1},removeFunction(token){if(token!==1)throw Error(token)}}});
  if(exports.main()!==42 || lines.join('')!=='冰🙂' || callbackResult!==10 || unavailable.length)throw Error(target+': shared host services failed');
  const p=1024,bytes=new Uint8Array(memory.buffer);bytes.set(new TextEncoder().encode('é🙂\0'),p);
  const field=await HaxeonWasmHost.instantiate(new WebAssembly.Module(fs.readFileSync(dir+'/wasm-utf8-field-'+target+'.wasm')),{memory,emscripten:{}});
  if(field.exports['wasm-utf8-field.copy'](p)!==42)throw Error(target+': UTF-8 field read failed');
  bytes.fill(120,p,p+6);
  if(field.exports['wasm-utf8-field.verify']()!==42)throw Error(target+': UTF-8 field did not copy');
 }
 // Host-managed v2 shared memory for wasm-gc (explicit host allocator, no fixed guest partition).
 {
  const memory=new WebAssembly.Memory({initial:16,maximum:64,shared:true});
  const lines=[];let callbackResult=null, cursor=65536, allocs=0;
  const contract={version:2,pageSize:65536,hostBase:0,hostLimit:0,guestBase:0,guestLimit:0,memorySize:4194304};
  const v2Module=new WebAssembly.Module(fs.readFileSync(dir+'/wasm-host-shared-memory-wasm-gc-v2.wasm'));
  const {exports,unavailable}=await HaxeonWasmHost.instantiate(v2Module,{memory,contract,print:x=>lines.push(x),
    allocate:size=>{const ptr=cursor; cursor+=Math.ceil(size/16)*16; allocs++; return ptr;},
    release:()=>{},
    emscripten:{addFunction(fn,signature){if(signature!=='ii')throw Error(signature);callbackResult=fn(7);return 1},removeFunction(token){if(token!==1)throw Error(token)}}});
  if(exports.main()!==42 || lines.join('')!=='冰🙂' || callbackResult!==10 || unavailable.length || allocs!==1)
    throw Error('wasm-gc v2 shared host services failed: allocs='+allocs);
  // A v1 wasm32 guest must be rejected against a v2 host-managed contract.
  let rejectedV1OnV2=false;
  try {
    await HaxeonWasmHost.instantiate(new WebAssembly.Module(fs.readFileSync(dir+'/wasm-host-shared-memory-wasm32.wasm')),{memory:new WebAssembly.Memory({initial:64,maximum:64,shared:true}),contract,emscripten:{}});
  } catch (e) {
    if (!String(e.message).includes('contract v1')) throw e;
    rejectedV1OnV2=true;
  }
  if (!rejectedV1OnV2) throw Error('v1 guest was unexpectedly accepted against v2 host contract');
 }
 console.log('PASS: both shared-memory backends (v1 and wasm-gc v2 host-managed), UTF-8 fields, printing, callbacks and math');
})().catch(e=>{console.error(e);process.exitCode=1});
JS
