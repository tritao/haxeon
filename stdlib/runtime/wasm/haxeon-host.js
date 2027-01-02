// Generated from compiler.backend.wasm.WasmHostEmitter.emitFull(). Do not edit directly.
"use strict";
var HaxeonWasmHost = (() => {
  class HaxeonExit extends Error {
    constructor(code) { super(`Sys.exit(${code})`); this.name = "HaxeonExit"; this.code = code; }
  }
  function wasmFrames() {
    const limit = Error.stackTraceLimit; Error.stackTraceLimit = 1000;
    const stack = String(new Error().stack); Error.stackTraceLimit = limit;
    const frames = [];
    for (const line of stack.split("\n")) {
      const index = /wasm-function\[\d+\]/.exec(line);
      if (!index) continue;
      const named = /^\s*at (.+?) \(/.exec(line) ?? /^([^@\s]+)@/.exec(line);
      frames.push(named ? named[1] : index[0]);
    }
    return frames;
  }
  function uncaughtText(exports, error) {
    const tag = exports && exports.__haxeon_exception, text = exports && exports["runtime.wasm.Uncaught.text"];
    if (!(error instanceof WebAssembly.Exception) || !tag || !error.is(tag) || typeof text !== "function") return null;
    const thrown = error.getArg(tag, 0);
    const isNull = v => v === null || v === 0;
    let value = text(thrown);
    if (isNull(value)) value = exports["runtime.wasm.HostError.text"]?.(thrown) ?? null;
    if (isNull(value)) return "Uncaught exception";
    const read = t => {
      const len = exports["runtime.wasm.Uncaught.byteLength"](t), bytes = new Uint8Array(len);
      for (let i = 0; i < len; i++) bytes[i] = exports["runtime.wasm.Uncaught.byteAt"](t, i);
      return new TextDecoder().decode(bytes);
    };
    const stack = exports["runtime.wasm.UncaughtStack.text"];
    return "Uncaught exception: " + read(value) + (typeof stack === "function" ? read(stack(thrown)) : "");
  }
  function reported(exports, error) {
    const text = uncaughtText(exports, error);
    return text === null ? error : new Error(text, {cause: error});
  }
  const CONTRACT_FIELDS = ["version","pageSize","hostBase","hostLimit","guestBase","guestLimit","memorySize"];
  function memoryContract(module) {
    const sections = WebAssembly.Module.customSections(module, "haxeon.memory.contract");
    if (sections.length === 0) return null;
    const v = new DataView(sections[0]);
    return {version:v.getUint8(3),pageSize:v.getUint32(4,true),hostBase:v.getUint32(8,true),hostLimit:v.getUint32(12,true),guestBase:v.getUint32(16,true),guestLimit:v.getUint32(20,true),memorySize:v.getUint32(24,true)};
  }
  function scalarRuntime() { return {__sys_monotonic_time:()=>performance.now()/1000,__math_ceil:Math.ceil,__math_floor:Math.floor,__math_round:Math.round,__math_is_nan:Number.isNaN,__math_fmod:(a,b)=>a%b,__math_pow:Math.pow,__math_sqrt:Math.sqrt,__math_sin:Math.sin,__math_cos:Math.cos,__math_tan:Math.tan,__math_atan2:Math.atan2,__math_log:Math.log,__math_exp:Math.exp,__math_abs:Math.abs,__math_min:Math.min,__math_max:Math.max}; }
  function nodeStream(name) {
    const node = typeof process === "object" && process !== null && process.versions?.node;
    if (!node || !(name in process)) return null;
    let stream = null;
    const ignore = () => {}, expectError = () => { if (stream.listenerCount("error") === 0) stream.once("error", ignore); };
    const written = err => { if (err) expectError(); };
    return bytes => { stream ??= process[name]; expectError(); try { stream.write(bytes.slice(), written); } finally { stream.removeListener("error", ignore); } };
  }
  async function instantiate(source, opts = {}) {
    const {emscripten, contract, print, printError, write, writeError, wrap = null, args = []} = opts;
    let memory = opts.memory;
    const allocate = opts.allocate ?? (emscripten && emscripten._malloc), release = opts.release ?? (emscripten && emscripten._free);
    const module = source instanceof WebAssembly.Module ? source
      : await WebAssembly.compileStreaming(source instanceof Response || source instanceof Promise ? source : fetch(source));
    const guestContract = memoryContract(module);
    if (contract && guestContract) {
      if (contract.version === 2 && guestContract.version === 1) throw new Error("guest requires partitioned linear memory (contract v1), but host uses host-managed memory (contract v2)");
      if (contract.version === 1 && guestContract.version === 1) {
        for (const f of CONTRACT_FIELDS) if (guestContract[f] !== contract[f]) throw new Error(`guest and host memory contracts differ in ${f}`);
      } else if (guestContract.version === 2) {
        if (guestContract.pageSize !== contract.pageSize) throw new Error("guest and host memory contracts differ in pageSize");
        if (contract.version === 2 && guestContract.memorySize !== contract.memorySize) throw new Error("guest and host memory contracts differ in memorySize");
      } else throw new Error(`unsupported guest memory contract version ${guestContract.version}`);
    }
    let exports = null;
    const decodable = b => typeof SharedArrayBuffer !== "undefined" && b.buffer instanceof SharedArrayBuffer ? b.slice() : b;
    const decoder = new TextDecoder();
    const cBytes = ptr => { const b = new Uint8Array(memory.buffer), s = ptr >>> 0; if (s >= b.length) return b.subarray(0, 0); const e = b.indexOf(0, s); return b.subarray(s, e < 0 ? b.length : e); };
    const cString = ptr => { const b = new Uint8Array(memory.buffer), s = ptr >>> 0; if (s >= b.length) return ""; const e = b.indexOf(0, s); const v = b.subarray(s, e < 0 ? b.length : e); return v.length === 0 ? "" : decoder.decode(decodable(v)); };
    const encoder = new TextEncoder();
    const streams = [write ?? (print === undefined ? nodeStream("stdout") : null), writeError ?? (printError === undefined ? nodeStream("stderr") : null)];
    const open = [false, false], pending = ["", ""], sinks = [print ?? (l => console.log(l)), printError ?? (l => console.error(l))];
    const outDec = [new TextDecoder("utf-8", {ignoreBOM: true}), new TextDecoder("utf-8", {ignoreBOM: true})];
    const addText = (s, t) => { const lines = (pending[s] + t).split("\n"); pending[s] = lines.pop(); for (const l of lines) sinks[s](l); };
    const writeBytes = (b, s) => { if (b.length === 0) return; const raw = streams[s]; if (raw) { open[s] = b[b.length - 1] !== 10; raw(b); } else addText(s, outDec[s].decode(decodable(b), {stream: true})); };
    const flushOutput = err => { const s = err ? 1 : 0; if (open[s]) { open[s] = false; streams[s](new Uint8Array([10])); } addText(s, outDec[s].decode()); if (pending[s].length) { sinks[s](pending[s]); pending[s] = ""; } };
    const flush = () => { flushOutput(0); flushOutput(1); };
    let stackBytes = new Uint8Array(0);
    const argAddrs = [];
    const argAddr = i => {
      if (argAddrs[i] === undefined) {
        if (typeof allocate !== "function") return fail("The host does not provide memory for the program's arguments");
        const b = encoder.encode(String(args[i]) + "\0"), a = allocate(b.length) >>> 0;
        if (!a) return fail("Allocating the program's arguments failed");
        new Uint8Array(memory.buffer, a, b.length).set(b);
        argAddrs[i] = a;
      }
      return argAddrs[i];
    };
    let nextTimerId = 1; const timers = new Map();
    const fail = message => {
      const tag = exports && exports.__haxeon_exception, create = exports && exports["runtime.wasm.HostError.fromLinear"];
      if (tag && create && allocate && release) {
        const b = encoder.encode(message), a = allocate(b.length || 1);
        if (a) { let err; try { new Uint8Array(memory.buffer, a >>> 0, b.length).set(b); err = create(a, b.length); } finally { release(a); } throw new WebAssembly.Exception(tag, [err]); }
      }
      throw new Error(message);
    };
    const imports = {
      env: {memory},
      haxeon_host: {print: p => writeBytes(cBytes(p), 0), write_bytes: (p, l, e) => writeBytes(new Uint8Array(memory.buffer, p >>> 0, l >>> 0), e ? 1 : 0), flush_output: flushOutput, date_now: () => Date.now(), date_timezone_offset: t => -new Date(t).getTimezoneOffset(), argument_count: () => args.length, argument: i => (i >= 0 && i < args.length) ? argAddr(i) : fail(`Argument ${i} is out of range`), callback_create: (e, s, id) => { if (typeof emscripten?.addFunction !== "function") return fail("The host does not provide native callbacks"); const t = exports[cString(e)]; if (typeof t !== "function") return fail(`The guest does not export callback entry ${cString(e)}`); return emscripten.addFunction((...a) => t(id, ...a), cString(s)); }, callback_close: i => { if (typeof emscripten?.removeFunction !== "function") return fail("The host does not provide native callbacks"); emscripten.removeFunction(i); }, stack_capture: () => { stackBytes = encoder.encode(wasmFrames().join("\n")); return stackBytes.length; }, stack_byte: i => stackBytes[i] ?? 0, haxeon_host_random_bytes: (p, l) => { const c = l >>> 0; if (c === 0) return 1; const cr = globalThis.crypto; if (!cr || typeof cr.getRandomValues !== "function" || !memory) return 0; const s = p >>> 0, buf = memory.buffer; if (s + c > buf.byteLength) return 0; const sh = typeof SharedArrayBuffer !== "undefined" && buf instanceof SharedArrayBuffer; for (let o = 0; o < c; o += 65536) { const n = Math.min(65536, c - o); if (sh) { const tmp = new Uint8Array(n); cr.getRandomValues(tmp); new Uint8Array(buf, s + o, n).set(tmp); } else cr.getRandomValues(new Uint8Array(buf, s + o, n)); } return 1; }, haxeon_host_set_timeout: (d, cb) => { const id = nextTimerId++; const h = setTimeout(() => { timers.delete(id); const fn = exports && exports["runtime.wasm.Callbacks.invokeHost"]; if (typeof fn === "function") fn(cb); }, Math.max(0, d | 0)); timers.set(id, h); return id; }, haxeon_host_clear_timeout: id => { const h = timers.get(id); if (h !== undefined) { timers.delete(id); clearTimeout(h); } }},
      std: {sys_time: () => Date.now() / 1000, sys_cpu_time: () => performance.now() / 1000, sys_thread_cpu_time: () => performance.now() / 1000, sys_process_memory: () => memory ? memory.buffer.byteLength : 0, sys_getpid: () => 1, sys_sleep: () => {}, sys_get_char: () => -1, sys_exit: code => { flush(); throw new HaxeonExit(code); }},
      haxeon_runtime: Object.assign(scalarRuntime(), {native_alloc: size => { if (size <= 0) return fail("Native memory allocation size must be positive"); if (typeof allocate !== "function") return fail("The host does not provide native memory allocation"); const a = allocate(size); if (!a) return fail("Native memory allocation failed"); return a; }, native_free: a => { if (!a) return; if (typeof release !== "function") return fail("The host does not provide native memory release"); release(a); }})
    };
    const unavailable = new Set();
    for (const entry of WebAssembly.Module.imports(module)) {
      if (entry.kind !== "function" || (imports[entry.module] && Object.hasOwn(imports[entry.module], entry.name))) continue;
      const table = imports[entry.module] ??= Object.create(null);
      const hosted = emscripten?.["_" + entry.name];
      if (typeof hosted === "function" && !["haxeon_host","std","haxeon_runtime"].includes(entry.module)) { table[entry.name] = wrap ? wrap(entry.module, entry.name, hosted) : hosted; continue; }
      unavailable.add(entry.module);
      table[entry.name] = () => fail(`${entry.module}.${entry.name} is not available in this build`);
    }
    const instance = await WebAssembly.instantiate(module, imports);
    exports = instance.exports;
    memory ??= exports.memory;
    return {instance, exports, unavailable: [...unavailable].sort(), flush};
  }
  function emscriptenContract(Module, hostMemory) {
    const c = {
      version: Module["_haxeon_memory_contract_version"]() >>> 0,
      pageSize: Module["_haxeon_memory_contract_page_size"]() >>> 0,
      hostBase: Module["_haxeon_memory_contract_host_base"]() >>> 0,
      hostLimit: Module["_haxeon_memory_contract_host_limit"]() >>> 0,
      guestBase: Module["_haxeon_memory_contract_guest_base"]() >>> 0,
      guestLimit: Module["_haxeon_memory_contract_guest_limit"]() >>> 0,
      memorySize: Module["_haxeon_memory_contract_memory_size"]() >>> 0
    };
    const status = Module["_haxeon_memory_contract_status"]();
    if (c.version === 1) {
      if (status !== 0) throw new Error("native heap crossed the Haxeon guest boundary");
      if (c.hostBase !== 0 || c.hostLimit !== c.guestBase || c.guestBase >= c.guestLimit || c.guestLimit !== c.memorySize || c.pageSize !== 65536 || c.memorySize % c.pageSize !== 0) throw new Error("native memory partition is invalid");
      if (!hostMemory || hostMemory.buffer.byteLength !== c.memorySize) throw new Error("shared memory size does not match the Haxeon contract");
      return c;
    }
    if (c.version === 2) {
      if (status !== 0) throw new Error("native host memory initialization failed");
      if (c.hostBase !== 0 || c.hostLimit !== 0 || c.guestBase !== 0 || c.guestLimit !== 0 || c.pageSize !== 65536 || c.memorySize % c.pageSize !== 0) throw new Error("host-managed memory contract is invalid");
      if (!hostMemory || (c.memorySize !== 0 && hostMemory.buffer.byteLength > c.memorySize)) throw new Error("host memory does not satisfy the Haxeon contract");
      return c;
    }
    throw new Error("unsupported memory contract version " + c.version);
  }
  async function instantiateEmscripten(url, imports, onBytes = () => {}) {
    const response = await fetch(url);
    if (!response.ok) throw new Error(`Could not fetch ${url}: HTTP ${response.status}`);
    const bytes = await response.arrayBuffer(); onBytes(bytes);
    const {instance} = await WebAssembly.instantiate(bytes, imports);
    const memory = Object.values(instance.exports).find(v => v instanceof WebAssembly.Memory) || (imports && imports.env && imports.env.memory instanceof WebAssembly.Memory ? imports.env.memory : null);
    return {instance, memory};
  }
  function announce(state) {
    if (typeof document === "undefined") return;
    document.documentElement.dataset.haxeonApp = state;
    if (window.parent !== window && location.origin !== "null") window.parent.postMessage({type: "haxeon-app", state}, location.origin);
  }
  function runApp(exports, {onPresented, onFrame, onStopped, onError, wakeOnDemand, frameStats} = {}, host) {
    const tick = exports["haxeon.platform.app.BrowserHost.tick"];
    if (typeof tick !== "function") throw new Error("The app is missing its platform tick export");
    const wakeDelay = exports["haxeon.platform.app.BrowserHost.wakeDelay"], frameCount = exports["haxeon.platform.app.BrowserHost.frameCount"];
    const canSleep = wakeOnDemand && host && typeof wakeDelay === "function";
    let presented = false, active = true, ticking = false, woken = false, frame = null, timer = null;
    if (frameStats) Object.assign(frameStats, {ticks: 0, submissions: 0, presentations: 0});
    function wake() {
      if (!active) return; if (ticking) { woken = true; return; } if (frame !== null) return;
      if (timer !== null) { clearTimeout(timer); timer = null; }
      frame = requestAnimationFrame(advance);
    }
    function stop() { active = false; if (canSleep && host.haxeonWake === wake) delete host.haxeonWake; }
    function advance() {
      frame = timer = null; ticking = true; woken = false;
      try {
        const status = tick();
        if (frameStats) { frameStats.ticks++; if (status !== 2 && typeof frameCount === "function") { frameStats.submissions = frameCount(false); frameStats.presentations = frameCount(true); } }
        if (status === 2) { stop(); announce("stopped"); onStopped?.(); return; }
        if (status === 1) { if (!presented) { presented = true; announce("ready"); onPresented?.(); } onFrame?.(exports); }
        const delay = canSleep && host.haxeonWakeSupported ? wakeDelay() : 0;
        if (woken || delay <= 0) frame = requestAnimationFrame(advance);
        else if (Number.isFinite(delay)) timer = setTimeout(advance, Math.min(delay * 1000, 2147483647));
      } catch (error) {
        stop();
        if (error instanceof HaxeonExit && error.code === 0) { announce("stopped"); onStopped?.(); return; }
        announce("failed"); if (onError) onError(reported(exports, error)); else throw reported(exports, error);
      } finally { ticking = false; }
    }
    if (canSleep) host.haxeonWake = wake;
    frame = requestAnimationFrame(advance);
  }
  function queryArguments(search = typeof location === "undefined" ? "" : location.search) {
    return [...new URLSearchParams(search)].map(([n, v]) => v === "" ? `--${n}` : `--${n}=${v}`);
  }
  async function mountApp(module, canvas, callbacks) {
    try { return await loadAndRun(module, canvas, callbacks); } catch (error) { announce("failed"); throw error; }
  }
  async function loadAndRun(module, canvas, callbacks) {
    const inWorker = typeof document === "undefined";
    const hostUrl = new URL("./host/host.js", inWorker ? location.href : document.baseURI);
    let memory;
    const emscripten = await new Promise((resolve, reject) => {
      globalThis.Module = {
        canvas,
        instantiateWasm(imports, receiveInstance) {
          instantiateEmscripten(new URL("host.wasm", hostUrl), imports).then(r => { memory = r.memory; receiveInstance(r.instance); }).catch(reject);
          return {};
        },
        onRuntimeInitialized() { resolve(globalThis.Module); },
        onAbort(reason) { reject(new Error(reason)); }
      };
      if (inWorker) { importScripts(hostUrl.href); return; }
      const script = document.createElement("script"); script.src = hostUrl;
      script.onerror = () => reject(new Error(`Could not load the app's native host (${hostUrl})`));
      document.head.append(script);
    });
    callbacks?.onHost?.(emscripten);
    const contract = emscriptenContract(emscripten, memory);
    const guest = await instantiate(module, {emscripten, memory, contract, args: queryArguments()});
    try { guest.exports.main(); } catch (error) {
      if (!(error instanceof HaxeonExit && error.code === 0)) throw reported(guest.exports, error);
      announce("stopped"); callbacks?.onStopped?.(); return guest.exports;
    }
    runApp(guest.exports, callbacks, emscripten);
    return guest.exports;
  }
  return {instantiate, HaxeonExit, uncaughtText, memoryContract, scalarRuntime, emscriptenContract, instantiateEmscripten, runApp, mountApp, queryArguments};
})();
