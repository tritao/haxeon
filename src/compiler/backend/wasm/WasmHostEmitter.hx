package compiler.backend.wasm;

import compiler.backend.MemoryContract.MemoryContractCodec;
import compiler.backend.wasm.WasmModule.WasmModule;
import std.bytes.Bytes;
import std.text.StringBuilder;

/** Capabilities a compiled Wasm module requires from `HaxeonWasmHost`, derived directly from its import/export tables. */
typedef WasmHostRequirements = {
	final importsEnvMemory:Bool;
	final haxeonHost:Map<String, Bool>;
	final stdImports:Map<String, Bool>;
	final runtimeImports:Map<String, Bool>;
	final hasExternalImports:Bool;
	final hasMemoryContract:Bool;
	final hasExceptionTag:Bool;
	final hasUncaughtText:Bool;
	final hasUncaughtStack:Bool;
	final hasHostErrorText:Bool;
	final hasHostErrorFromLinear:Bool;
	final hasBrowserApp:Bool;
}

/**
 * Structural, import-driven emitter for `HaxeonWasmHost` (`haxeon-host.js`).
 *
 * Emits only the runtime helpers, import namespaces, import entries, and host capabilities that the compiled Wasm
 * module actually imports or exports, with zero post-hoc JS stripping. Works identically for `wasm-gc` and `wasm32`.
 */
class WasmHostEmitter {
	static final SCALAR_RUNTIME_IMPORTS = [
		"__sys_monotonic_time",
		"__math_ceil",
		"__math_floor",
		"__math_round",
		"__math_is_nan",
		"__math_fmod",
		"__math_pow",
		"__math_sqrt",
		"__math_sin",
		"__math_cos",
		"__math_tan",
		"__math_atan2",
		"__math_log",
		"__math_exp",
		"__math_abs",
		"__math_min",
		"__math_max"
	];

	/** Derives host requirements directly from an in-memory `WasmModule`. */
	public static function analyzeModule(module:WasmModule):WasmHostRequirements {
		var haxeonHost = new Map<String, Bool>(),
			stdImports = new Map<String, Bool>(),
			runtimeImports = new Map<String, Bool>(),
			importsEnvMemory = module.importMemory,
			hasExternalImports = false,
			hasMemoryContract = false,
			hasExceptionTag = false,
			hasUncaughtText = false,
			hasUncaughtStack = false,
			hasHostErrorText = false,
			hasHostErrorFromLinear = false,
			hasBrowserApp = false;
		for (imp in module.imports)
			recordImport(imp.module, imp.name, haxeonHost, stdImports, runtimeImports,
				() -> hasExternalImports = true);
		for (exp in module.exports) {
			if (exp.name == "__haxeon_exception")
				hasExceptionTag = true;
			else if (exp.name == "runtime.wasm.Uncaught.text")
				hasUncaughtText = true;
			else if (exp.name == "runtime.wasm.UncaughtStack.text")
				hasUncaughtStack = true;
			else if (exp.name == "runtime.wasm.HostError.text")
				hasHostErrorText = true;
			else if (exp.name == "runtime.wasm.HostError.fromLinear")
				hasHostErrorFromLinear = true;
			else if (exp.name == "haxeon.platform.app.BrowserHost.tick")
				hasBrowserApp = true;
		}
		for (section in module.customSections)
			if (section.name == MemoryContractCodec.SECTION_NAME)
				hasMemoryContract = true;
		return {
			importsEnvMemory: importsEnvMemory,
			haxeonHost: haxeonHost,
			stdImports: stdImports,
			runtimeImports: runtimeImports,
			hasExternalImports: hasExternalImports,
			hasMemoryContract: hasMemoryContract,
			hasExceptionTag: hasExceptionTag,
			hasUncaughtText: hasUncaughtText,
			hasUncaughtStack: hasUncaughtStack,
			hasHostErrorText: hasHostErrorText,
			hasHostErrorFromLinear: hasHostErrorFromLinear,
			hasBrowserApp: hasBrowserApp
		};
	}

	/** Derives host requirements by scanning the binary sections (custom, import, export) of an encoded Wasm module. */
	public static function analyzeBytes(bytes:Bytes):WasmHostRequirements {
		var haxeonHost = new Map<String, Bool>(),
			stdImports = new Map<String, Bool>(),
			runtimeImports = new Map<String, Bool>(),
			importsEnvMemory = false,
			hasExternalImports = false,
			hasMemoryContract = false,
			hasExceptionTag = false,
			hasUncaughtText = false,
			hasUncaughtStack = false,
			hasHostErrorText = false,
			hasHostErrorFromLinear = false,
			hasBrowserApp = false;
		if (bytes.length >= 8 && bytes.getInt32(0) == 0x6d736100) {
			var position = 8;
			function unsigned():Int {
				var result = 0, shift = 0, byte = 0;
				do {
					byte = bytes.get(position++);
					result |= (byte & 0x7f) << shift;
					shift += 7;
				} while (byte & 0x80 != 0);
				return result;
			}
			function readName():String {
				var length = unsigned(), text = bytes.getString(position, length);
				position += length;
				return text;
			}
			function skipLimits():Void {
				var flags = bytes.get(position++);
				unsigned();
				if (flags & 1 != 0)
					unsigned();
			}
			function skipValueType():Void {
				var code = bytes.get(position++);
				if (code == 0x63 || code == 0x64)
					unsigned();
			}
			while (position < bytes.length) {
				var id = bytes.get(position++), size = unsigned(), end = position + size;
				if (id == 0) {
					var sectionName = readName();
					if (sectionName == MemoryContractCodec.SECTION_NAME)
						hasMemoryContract = true;
				} else if (id == 2) {
					for (_ in 0...unsigned()) {
						var mod = readName(), field = readName(), kind = bytes.get(position++);
						switch kind {
							case 0:
								unsigned();
								recordImport(mod, field, haxeonHost, stdImports, runtimeImports,
									() -> hasExternalImports = true);
							case 1:
								skipValueType();
								skipLimits();
							case 2:
								skipLimits();
								if (mod == "env" && field == "memory")
									importsEnvMemory = true;
							case 3:
								skipValueType();
								position++;
							case 4:
								position++;
								unsigned();
							default:
								break;
						}
					}
				} else if (id == 7) {
					for (_ in 0...unsigned()) {
						var expName = readName(), kind = bytes.get(position++);
						unsigned();
						if (kind == 4 && expName == "__haxeon_exception")
							hasExceptionTag = true;
						else if (kind == 0) {
							if (expName == "runtime.wasm.Uncaught.text")
								hasUncaughtText = true;
							else if (expName == "runtime.wasm.UncaughtStack.text")
								hasUncaughtStack = true;
							else if (expName == "runtime.wasm.HostError.text")
								hasHostErrorText = true;
							else if (expName == "runtime.wasm.HostError.fromLinear")
								hasHostErrorFromLinear = true;
							else if (expName == "haxeon.platform.app.BrowserHost.tick")
								hasBrowserApp = true;
						}
					}
				}
				position = end;
			}
		}
		return {
			importsEnvMemory: importsEnvMemory,
			haxeonHost: haxeonHost,
			stdImports: stdImports,
			runtimeImports: runtimeImports,
			hasExternalImports: hasExternalImports,
			hasMemoryContract: hasMemoryContract,
			hasExceptionTag: hasExceptionTag,
			hasUncaughtText: hasUncaughtText,
			hasUncaughtStack: hasUncaughtStack,
			hasHostErrorText: hasHostErrorText,
			hasHostErrorFromLinear: hasHostErrorFromLinear,
			hasBrowserApp: hasBrowserApp
		};
	}

	static function recordImport(mod:String, field:String, haxeonHost:Map<String, Bool>, stdImports:Map<String, Bool>,
			runtimeImports:Map<String, Bool>, onExternal:() -> Void):Void {
		if (mod == "haxeon_host")
			haxeonHost.set(field, true);
		else if (mod == "std")
			stdImports.set(field, true);
		else if (mod == "haxeon_runtime")
			runtimeImports.set(field, true);
		else
			onExternal();
	}

	/** Emits a minimal, standalone `haxeon-host.js` tailored to `module`. */
	public static function emit(module:WasmModule, includeBrowserApp:Bool = false):String
		return emitForRequirements(analyzeModule(module), includeBrowserApp);

	/** Emits a minimal, standalone `haxeon-host.js` tailored to the encoded Wasm binary `bytes`. */
	public static function emitFromBytes(bytes:Bytes, includeBrowserApp:Bool = false):String
		return emitForRequirements(analyzeBytes(bytes), includeBrowserApp);

	/** Emits a minimal, standalone `haxeon-host.js` containing only what `req` requires. */
	public static function emitForRequirements(req:WasmHostRequirements, includeBrowserApp:Bool = false):String {
		var browser = includeBrowserApp || req.hasBrowserApp;
		var hh = req.haxeonHost, st = req.stdImports, rt = req.runtimeImports;
		var hasPrint = hh.exists("print"),
			hasWriteBytes = hh.exists("write_bytes"),
			hasFlushOutput = hh.exists("flush_output"),
			hasOutput = hasPrint || hasWriteBytes || hasFlushOutput;
		var hasDateNow = hh.exists("date_now"),
			hasTzOffset = hh.exists("date_timezone_offset"),
			hasArgCount = hh.exists("argument_count"),
			hasArg = hh.exists("argument"),
			hasCbCreate = hh.exists("callback_create"),
			hasCbClose = hh.exists("callback_close"),
			hasStackCapture = hh.exists("stack_capture"),
			hasStackByte = hh.exists("stack_byte"),
			hasRandom = hh.exists("haxeon_host_random_bytes"),
			hasSetTimeout = hh.exists("haxeon_host_set_timeout"),
			hasClearTimeout = hh.exists("haxeon_host_clear_timeout");
		var hasSysTime = st.exists("sys_time"),
			hasSysCpuTime = st.exists("sys_cpu_time"),
			hasSysThreadCpuTime = st.exists("sys_thread_cpu_time"),
			hasSysProcMem = st.exists("sys_process_memory"),
			hasSysGetPid = st.exists("sys_getpid"),
			hasSysSleep = st.exists("sys_sleep"),
			hasSysGetChar = st.exists("sys_get_char"),
			hasSysExit = st.exists("sys_exit");
		var hasNativeAlloc = rt.exists("native_alloc"),
			hasNativeFree = rt.exists("native_free"),
			hasScalarRuntime = hasAnyScalarRuntime(rt);
		var needsExit = hasSysExit || browser,
			needsUncaught = req.hasExceptionTag && req.hasUncaughtText,
			needsContract = req.hasMemoryContract || browser,
			needsCBytes = hasPrint,
			needsCString = hasCbCreate,
			needsDecoder = needsCBytes || needsCString,
			needsHostErrorLinear = req.hasExceptionTag && req.hasHostErrorFromLinear,
			needsFail = hasArg || hasCbCreate || hasCbClose || hasNativeAlloc || hasNativeFree
				|| req.hasExternalImports,
			needsEncoder = hasArg || hasStackCapture || (needsFail && needsHostErrorLinear),
			needsMemory = req.importsEnvMemory || hasPrint || hasWriteBytes || hasArg || hasCbCreate || hasRandom
				|| hasSysProcMem || (needsFail && needsHostErrorLinear),
			needsSharedCheck = needsDecoder || hasOutput;

		var sb = new StringBuilder();
		sb.append('"use strict";\nvar HaxeonWasmHost = (() => {\n');
		var exportsList = ["instantiate"];

		if (needsExit) {
			exportsList.push("HaxeonExit");
			sb.append('  class HaxeonExit extends Error {\n'
				+ '    constructor(code) { super(`Sys.exit(\${code})`); this.name = "HaxeonExit"; this.code = code; }\n'
				+ '  }\n');
		}
		if (hasStackCapture) {
			sb.append('  function wasmFrames() {\n'
				+ '    const limit = Error.stackTraceLimit; Error.stackTraceLimit = 1000;\n'
				+ '    const stack = String(new Error().stack); Error.stackTraceLimit = limit;\n'
				+ '    const frames = [];\n'
				+ '    for (const line of stack.split("\\n")) {\n'
				+ '      const index = /wasm-function\\[\\d+\\]/.exec(line);\n'
				+ '      if (!index) continue;\n'
				+ '      const named = /^\\s*at (.+?) \\(/.exec(line) ?? /^([^@\\s]+)@/.exec(line);\n'
				+ '      frames.push(named ? named[1] : index[0]);\n'
				+ '    }\n'
				+ '    return frames;\n'
				+ '  }\n');
		}
		if (needsUncaught) {
			exportsList.push("uncaughtText");
			sb.append('  function uncaughtText(exports, error) {\n'
				+ '    const tag = exports && exports.__haxeon_exception, text = exports && exports["runtime.wasm.Uncaught.text"];\n'
				+ '    if (!(error instanceof WebAssembly.Exception) || !tag || !error.is(tag) || typeof text !== "function") return null;\n'
				+ '    const thrown = error.getArg(tag, 0);\n'
				+ '    const isNull = v => v === null || v === 0;\n'
				+ '    let value = text(thrown);\n');
			if (req.hasHostErrorText)
				sb.append('    if (isNull(value)) value = exports["runtime.wasm.HostError.text"]?.(thrown) ?? null;\n');
			sb.append('    if (isNull(value)) return "Uncaught exception";\n'
				+ '    const read = t => {\n'
				+ '      const len = exports["runtime.wasm.Uncaught.byteLength"](t), bytes = new Uint8Array(len);\n'
				+ '      for (let i = 0; i < len; i++) bytes[i] = exports["runtime.wasm.Uncaught.byteAt"](t, i);\n'
				+ '      return new TextDecoder().decode(bytes);\n'
				+ '    };\n');
			if (req.hasUncaughtStack)
				sb.append('    const stack = exports["runtime.wasm.UncaughtStack.text"];\n'
					+ '    return "Uncaught exception: " + read(value) + (typeof stack === "function" ? read(stack(thrown)) : "");\n');
			else
				sb.append('    return "Uncaught exception: " + read(value);\n');
			sb.append('  }\n');
			if (browser)
				sb.append('  function reported(exports, error) {\n'
					+ '    const text = uncaughtText(exports, error);\n'
					+ '    return text === null ? error : new Error(text, {cause: error});\n'
					+ '  }\n');
		} else if (browser) {
			sb.append('  function reported(_exports, error) { return error; }\n');
		}
		if (needsContract) {
			exportsList.push("memoryContract");
			sb.append('  const CONTRACT_FIELDS = ["version","pageSize","hostBase","hostLimit","guestBase","guestLimit","memorySize"];\n'
				+ '  function memoryContract(module) {\n'
				+ '    const sections = WebAssembly.Module.customSections(module, "haxeon.memory.contract");\n'
				+ '    if (sections.length === 0) return null;\n'
				+ '    const v = new DataView(sections[0]);\n'
				+ '    return {version:v.getUint8(3),pageSize:v.getUint32(4,true),hostBase:v.getUint32(8,true),hostLimit:v.getUint32(12,true),guestBase:v.getUint32(16,true),guestLimit:v.getUint32(20,true),memorySize:v.getUint32(24,true)};\n'
				+ '  }\n');
		}
		if (hasScalarRuntime) {
			exportsList.push("scalarRuntime");
			sb.append('  function scalarRuntime() { return {');
			var first = true;
			for (sym in SCALAR_RUNTIME_IMPORTS) {
				if (!rt.exists(sym))
					continue;
				if (!first)
					sb.append(",");
				first = false;
				sb.append(scalarRuntimeEntry(sym));
			}
			sb.append('}; }\n');
		}
		if (hasOutput) {
			sb.append('  function nodeStream(name) {\n'
				+ '    const node = typeof process === "object" && process !== null && process.versions?.node;\n'
				+ '    if (!node || !(name in process)) return null;\n'
				+ '    let stream = null;\n'
				+ '    const ignore = () => {}, expectError = () => { if (stream.listenerCount("error") === 0) stream.once("error", ignore); };\n'
				+ '    const written = err => { if (err) expectError(); };\n'
				+ '    return bytes => { stream ??= process[name]; expectError(); try { stream.write(bytes.slice(), written); } finally { stream.removeListener("error", ignore); } };\n'
				+ '  }\n');
		}

		sb.append('  async function instantiate(source, opts = {}) {\n'
			+ '    const {emscripten, contract, print, printError, write, writeError, wrap = null, args = []} = opts;\n'
			+ '    let memory = opts.memory;\n'
			+ '    const allocate = opts.allocate ?? (emscripten && emscripten._malloc), release = opts.release ?? (emscripten && emscripten._free);\n'
			+ '    const module = source instanceof WebAssembly.Module ? source\n'
			+ '      : await WebAssembly.compileStreaming(source instanceof Response || source instanceof Promise ? source : fetch(source));\n');
		if (needsContract) {
			sb.append('    const guestContract = memoryContract(module);\n'
				+ '    if (contract && guestContract) {\n'
				+ '      if (contract.version === 2 && guestContract.version === 1) throw new Error("guest requires partitioned linear memory (contract v1), but host uses host-managed memory (contract v2)");\n'
				+ '      if (contract.version === 1 && guestContract.version === 1) {\n'
				+ '        for (const f of CONTRACT_FIELDS) if (guestContract[f] !== contract[f]) throw new Error(`guest and host memory contracts differ in \${f}`);\n'
				+ '      } else if (guestContract.version === 2) {\n'
				+ '        if (guestContract.pageSize !== contract.pageSize) throw new Error("guest and host memory contracts differ in pageSize");\n'
				+ '        if (contract.version === 2 && guestContract.memorySize !== contract.memorySize) throw new Error("guest and host memory contracts differ in memorySize");\n'
				+ '      } else throw new Error(`unsupported guest memory contract version \${guestContract.version}`);\n'
				+ '    }\n');
		}
		sb.append('    let exports = null;\n');
		if (needsSharedCheck)
			sb.append('    const decodable = b => typeof SharedArrayBuffer !== "undefined" && b.buffer instanceof SharedArrayBuffer ? b.slice() : b;\n');
		if (needsDecoder)
			sb.append('    const decoder = new TextDecoder();\n');
		if (needsCBytes)
			sb.append('    const cBytes = ptr => { const b = new Uint8Array(memory.buffer), s = ptr >>> 0; if (s >= b.length) return b.subarray(0, 0); const e = b.indexOf(0, s); return b.subarray(s, e < 0 ? b.length : e); };\n');
		if (needsCString)
			sb.append('    const cString = ptr => { const b = new Uint8Array(memory.buffer), s = ptr >>> 0; if (s >= b.length) return ""; const e = b.indexOf(0, s); const v = b.subarray(s, e < 0 ? b.length : e); return v.length === 0 ? "" : decoder.decode(decodable(v)); };\n');
		if (needsEncoder)
			sb.append('    const encoder = new TextEncoder();\n');
		if (hasOutput) {
			sb.append('    const streams = [write ?? (print === undefined ? nodeStream("stdout") : null), writeError ?? (printError === undefined ? nodeStream("stderr") : null)];\n'
				+ '    const open = [false, false], pending = ["", ""], sinks = [print ?? (l => console.log(l)), printError ?? (l => console.error(l))];\n'
				+ '    const outDec = [new TextDecoder("utf-8", {ignoreBOM: true}), new TextDecoder("utf-8", {ignoreBOM: true})];\n'
				+ '    const addText = (s, t) => { const lines = (pending[s] + t).split("\\n"); pending[s] = lines.pop(); for (const l of lines) sinks[s](l); };\n'
				+ '    const writeBytes = (b, s) => { if (b.length === 0) return; const raw = streams[s]; if (raw) { open[s] = b[b.length - 1] !== 10; raw(b); } else addText(s, outDec[s].decode(decodable(b), {stream: true})); };\n'
				+ '    const flushOutput = err => { const s = err ? 1 : 0; if (open[s]) { open[s] = false; streams[s](new Uint8Array([10])); } addText(s, outDec[s].decode()); if (pending[s].length) { sinks[s](pending[s]); pending[s] = ""; } };\n'
				+ '    const flush = () => { flushOutput(0); flushOutput(1); };\n');
		} else {
			sb.append('    const flush = () => {};\n');
		}
		if (hasStackCapture || hasStackByte)
			sb.append('    let stackBytes = new Uint8Array(0);\n');
		if (hasArg) {
			sb.append('    const argAddrs = [];\n'
				+ '    const argAddr = i => {\n'
				+ '      if (argAddrs[i] === undefined) {\n'
				+ '        if (typeof allocate !== "function") return fail("The host does not provide memory for the program\'s arguments");\n'
				+ '        const b = encoder.encode(String(args[i]) + "\\0"), a = allocate(b.length) >>> 0;\n'
				+ '        if (!a) return fail("Allocating the program\'s arguments failed");\n'
				+ '        new Uint8Array(memory.buffer, a, b.length).set(b);\n'
				+ '        argAddrs[i] = a;\n'
				+ '      }\n'
				+ '      return argAddrs[i];\n'
				+ '    };\n');
		}
		if (hasSetTimeout || hasClearTimeout)
			sb.append('    let nextTimerId = 1; const timers = new Map();\n');
		if (needsFail) {
			if (needsHostErrorLinear)
				sb.append('    const fail = message => {\n'
					+ '      const tag = exports && exports.__haxeon_exception, create = exports && exports["runtime.wasm.HostError.fromLinear"];\n'
					+ '      if (tag && create && allocate && release) {\n'
					+ '        const b = encoder.encode(message), a = allocate(b.length || 1);\n'
					+ '        if (a) { let err; try { new Uint8Array(memory.buffer, a >>> 0, b.length).set(b); err = create(a, b.length); } finally { release(a); } throw new WebAssembly.Exception(tag, [err]); }\n'
					+ '      }\n'
					+ '      throw new Error(message);\n'
					+ '    };\n');
			else
				sb.append('    const fail = message => { throw new Error(message); };\n');
		}

		sb.append('    const imports = {\n');
		var firstNs = true;
		if (req.importsEnvMemory) {
			sb.append('      env: {memory}');
			firstNs = false;
		}
		var hhEntries:Array<String> = [];
		if (hasPrint) hhEntries.push('print: p => writeBytes(cBytes(p), 0)');
		if (hasWriteBytes)
			hhEntries.push('write_bytes: (p, l, e) => writeBytes(new Uint8Array(memory.buffer, p >>> 0, l >>> 0), e ? 1 : 0)');
		if (hasFlushOutput) hhEntries.push('flush_output: flushOutput');
		if (hasDateNow) hhEntries.push('date_now: () => Date.now()');
		if (hasTzOffset) hhEntries.push('date_timezone_offset: t => -new Date(t).getTimezoneOffset()');
		if (hasArgCount) hhEntries.push('argument_count: () => args.length');
		if (hasArg)
			hhEntries.push('argument: i => (i >= 0 && i < args.length) ? argAddr(i) : fail(`Argument \${i} is out of range`)');
		if (hasCbCreate)
			hhEntries.push('callback_create: (e, s, id) => { if (typeof emscripten?.addFunction !== "function") return fail("The host does not provide native callbacks"); const t = exports[cString(e)]; if (typeof t !== "function") return fail(`The guest does not export callback entry \${cString(e)}`); return emscripten.addFunction((...a) => t(id, ...a), cString(s)); }');
		if (hasCbClose)
			hhEntries.push('callback_close: i => { if (typeof emscripten?.removeFunction !== "function") return fail("The host does not provide native callbacks"); emscripten.removeFunction(i); }');
		if (hasStackCapture)
			hhEntries.push('stack_capture: () => { stackBytes = encoder.encode(wasmFrames().join("\\n")); return stackBytes.length; }');
		if (hasStackByte) hhEntries.push('stack_byte: i => stackBytes[i] ?? 0');
		if (hasRandom)
			hhEntries.push('haxeon_host_random_bytes: (p, l) => { const c = l >>> 0; if (c === 0) return 1; const cr = globalThis.crypto; if (!cr || typeof cr.getRandomValues !== "function" || !memory) return 0; const s = p >>> 0, buf = memory.buffer; if (s + c > buf.byteLength) return 0; const sh = typeof SharedArrayBuffer !== "undefined" && buf instanceof SharedArrayBuffer; for (let o = 0; o < c; o += 65536) { const n = Math.min(65536, c - o); if (sh) { const tmp = new Uint8Array(n); cr.getRandomValues(tmp); new Uint8Array(buf, s + o, n).set(tmp); } else cr.getRandomValues(new Uint8Array(buf, s + o, n)); } return 1; }');
		if (hasSetTimeout)
			hhEntries.push('haxeon_host_set_timeout: (d, cb) => { const id = nextTimerId++; const h = setTimeout(() => { timers.delete(id); const fn = exports && exports["runtime.wasm.Callbacks.invokeHost"]; if (typeof fn === "function") fn(cb); }, Math.max(0, d | 0)); timers.set(id, h); return id; }');
		if (hasClearTimeout)
			hhEntries.push('haxeon_host_clear_timeout: id => { const h = timers.get(id); if (h !== undefined) { timers.delete(id); clearTimeout(h); } }');
		if (hhEntries.length > 0) {
			if (!firstNs) sb.append(',\n');
			firstNs = false;
			sb.append('      haxeon_host: {' + hhEntries.join(', ') + '}');
		}
		var stdEntries:Array<String> = [];
		if (hasSysTime) stdEntries.push('sys_time: () => Date.now() / 1000');
		if (hasSysCpuTime) stdEntries.push('sys_cpu_time: () => performance.now() / 1000');
		if (hasSysThreadCpuTime) stdEntries.push('sys_thread_cpu_time: () => performance.now() / 1000');
		if (hasSysProcMem) stdEntries.push('sys_process_memory: () => memory ? memory.buffer.byteLength : 0');
		if (hasSysGetPid) stdEntries.push('sys_getpid: () => 1');
		if (hasSysSleep) stdEntries.push('sys_sleep: () => {}');
		if (hasSysGetChar) stdEntries.push('sys_get_char: () => -1');
		if (hasSysExit) stdEntries.push('sys_exit: code => { flush(); throw new HaxeonExit(code); }');
		if (stdEntries.length > 0) {
			if (!firstNs) sb.append(',\n');
			firstNs = false;
			sb.append('      std: {' + stdEntries.join(', ') + '}');
		}
		var rtEntries:Array<String> = [];
		if (hasNativeAlloc)
			rtEntries.push('native_alloc: size => { if (size <= 0) return fail("Native memory allocation size must be positive"); if (typeof allocate !== "function") return fail("The host does not provide native memory allocation"); const a = allocate(size); if (!a) return fail("Native memory allocation failed"); return a; }');
		if (hasNativeFree)
			rtEntries.push('native_free: a => { if (!a) return; if (typeof release !== "function") return fail("The host does not provide native memory release"); release(a); }');
		if (hasScalarRuntime || rtEntries.length > 0) {
			if (!firstNs) sb.append(',\n');
			firstNs = false;
			if (hasScalarRuntime && rtEntries.length > 0)
				sb.append('      haxeon_runtime: Object.assign(scalarRuntime(), {' + rtEntries.join(', ') + '})');
			else if (hasScalarRuntime)
				sb.append('      haxeon_runtime: scalarRuntime()');
			else
				sb.append('      haxeon_runtime: {' + rtEntries.join(', ') + '}');
		}
		sb.append('\n    };\n');

		if (req.hasExternalImports) {
			sb.append('    const unavailable = new Set();\n'
				+ '    for (const entry of WebAssembly.Module.imports(module)) {\n'
				+ '      if (entry.kind !== "function" || (imports[entry.module] && Object.hasOwn(imports[entry.module], entry.name))) continue;\n'
				+ '      const table = imports[entry.module] ??= Object.create(null);\n'
				+ '      const hosted = emscripten?.["_" + entry.name];\n'
				+ '      if (typeof hosted === "function" && !["haxeon_host","std","haxeon_runtime"].includes(entry.module)) { table[entry.name] = wrap ? wrap(entry.module, entry.name, hosted) : hosted; continue; }\n'
				+ '      unavailable.add(entry.module);\n'
				+ '      table[entry.name] = () => fail(`\${entry.module}.\${entry.name} is not available in this build`);\n'
				+ '    }\n');
		}
		sb.append('    const instance = await WebAssembly.instantiate(module, imports);\n'
			+ '    exports = instance.exports;\n');
		if (needsMemory)
			sb.append('    memory ??= exports.memory;\n');
		sb.append('    return {instance, exports, unavailable: '
			+ (req.hasExternalImports ? '[...unavailable].sort()' : '[]') + ', flush};\n'
			+ '  }\n');

		if (browser) {
			exportsList.push("emscriptenContract");
			exportsList.push("instantiateEmscripten");
			exportsList.push("runApp");
			exportsList.push("mountApp");
			exportsList.push("queryArguments");
			sb.append(browserAppGlue());
		}

		sb.append('  return {' + exportsList.join(', ') + '};\n})();\n');
		return sb.toString();
	}

	static function hasAnyScalarRuntime(rt:Map<String, Bool>):Bool {
		for (sym in SCALAR_RUNTIME_IMPORTS)
			if (rt.exists(sym))
				return true;
		return false;
	}

	static function scalarRuntimeEntry(sym:String):String
		return switch sym {
			case "__sys_monotonic_time": '__sys_monotonic_time:()=>performance.now()/1000';
			case "__math_ceil": '__math_ceil:Math.ceil';
			case "__math_floor": '__math_floor:Math.floor';
			case "__math_round": '__math_round:Math.round';
			case "__math_is_nan": '__math_is_nan:Number.isNaN';
			case "__math_fmod": '__math_fmod:(a,b)=>a%b';
			case "__math_pow": '__math_pow:Math.pow';
			case "__math_sqrt": '__math_sqrt:Math.sqrt';
			case "__math_sin": '__math_sin:Math.sin';
			case "__math_cos": '__math_cos:Math.cos';
			case "__math_tan": '__math_tan:Math.tan';
			case "__math_atan2": '__math_atan2:Math.atan2';
			case "__math_log": '__math_log:Math.log';
			case "__math_exp": '__math_exp:Math.exp';
			case "__math_abs": '__math_abs:Math.abs';
			case "__math_min": '__math_min:Math.min';
			case "__math_max": '__math_max:Math.max';
			default: "";
		};

	static function browserAppGlue():String
		return '  function emscriptenContract(Module, hostMemory) {\n'
			+ '    const c = {\n'
			+ '      version: Module["_haxeon_memory_contract_version"]() >>> 0,\n'
			+ '      pageSize: Module["_haxeon_memory_contract_page_size"]() >>> 0,\n'
			+ '      hostBase: Module["_haxeon_memory_contract_host_base"]() >>> 0,\n'
			+ '      hostLimit: Module["_haxeon_memory_contract_host_limit"]() >>> 0,\n'
			+ '      guestBase: Module["_haxeon_memory_contract_guest_base"]() >>> 0,\n'
			+ '      guestLimit: Module["_haxeon_memory_contract_guest_limit"]() >>> 0,\n'
			+ '      memorySize: Module["_haxeon_memory_contract_memory_size"]() >>> 0\n'
			+ '    };\n'
			+ '    const status = Module["_haxeon_memory_contract_status"]();\n'
			+ '    if (c.version === 1) {\n'
			+ '      if (status !== 0) throw new Error("native heap crossed the Haxeon guest boundary");\n'
			+ '      if (c.hostBase !== 0 || c.hostLimit !== c.guestBase || c.guestBase >= c.guestLimit || c.guestLimit !== c.memorySize || c.pageSize !== 65536 || c.memorySize % c.pageSize !== 0) throw new Error("native memory partition is invalid");\n'
			+ '      if (!hostMemory || hostMemory.buffer.byteLength !== c.memorySize) throw new Error("shared memory size does not match the Haxeon contract");\n'
			+ '      return c;\n'
			+ '    }\n'
			+ '    if (c.version === 2) {\n'
			+ '      if (status !== 0) throw new Error("native host memory initialization failed");\n'
			+ '      if (c.hostBase !== 0 || c.hostLimit !== 0 || c.guestBase !== 0 || c.guestLimit !== 0 || c.pageSize !== 65536 || c.memorySize % c.pageSize !== 0) throw new Error("host-managed memory contract is invalid");\n'
			+ '      if (!hostMemory || (c.memorySize !== 0 && hostMemory.buffer.byteLength > c.memorySize)) throw new Error("host memory does not satisfy the Haxeon contract");\n'
			+ '      return c;\n'
			+ '    }\n'
			+ '    throw new Error("unsupported memory contract version " + c.version);\n'
			+ '  }\n'
			+ '  async function instantiateEmscripten(url, imports, onBytes = () => {}) {\n'
			+ '    const response = await fetch(url);\n'
			+ '    if (!response.ok) throw new Error(`Could not fetch \${url}: HTTP \${response.status}`);\n'
			+ '    const bytes = await response.arrayBuffer(); onBytes(bytes);\n'
			+ '    const {instance} = await WebAssembly.instantiate(bytes, imports);\n'
			+ '    const memory = Object.values(instance.exports).find(v => v instanceof WebAssembly.Memory) || (imports && imports.env && imports.env.memory instanceof WebAssembly.Memory ? imports.env.memory : null);\n'
			+ '    return {instance, memory};\n'
			+ '  }\n'
			+ '  function announce(state) {\n'
			+ '    if (typeof document === "undefined") return;\n'
			+ '    document.documentElement.dataset.haxeonApp = state;\n'
			+ '    if (window.parent !== window && location.origin !== "null") window.parent.postMessage({type: "haxeon-app", state}, location.origin);\n'
			+ '  }\n'
			+ '  function runApp(exports, {onPresented, onFrame, onStopped, onError, wakeOnDemand, frameStats} = {}, host) {\n'
			+ '    const tick = exports["haxeon.platform.app.BrowserHost.tick"];\n'
			+ '    if (typeof tick !== "function") throw new Error("The app is missing its platform tick export");\n'
			+ '    const wakeDelay = exports["haxeon.platform.app.BrowserHost.wakeDelay"], frameCount = exports["haxeon.platform.app.BrowserHost.frameCount"];\n'
			+ '    const canSleep = wakeOnDemand && host && typeof wakeDelay === "function";\n'
			+ '    let presented = false, active = true, ticking = false, woken = false, frame = null, timer = null;\n'
			+ '    if (frameStats) Object.assign(frameStats, {ticks: 0, submissions: 0, presentations: 0});\n'
			+ '    function wake() {\n'
			+ '      if (!active) return; if (ticking) { woken = true; return; } if (frame !== null) return;\n'
			+ '      if (timer !== null) { clearTimeout(timer); timer = null; }\n'
			+ '      frame = requestAnimationFrame(advance);\n'
			+ '    }\n'
			+ '    function stop() { active = false; if (canSleep && host.haxeonWake === wake) delete host.haxeonWake; }\n'
			+ '    function advance() {\n'
			+ '      frame = timer = null; ticking = true; woken = false;\n'
			+ '      try {\n'
			+ '        const status = tick();\n'
			+ '        if (frameStats) { frameStats.ticks++; if (status !== 2 && typeof frameCount === "function") { frameStats.submissions = frameCount(false); frameStats.presentations = frameCount(true); } }\n'
			+ '        if (status === 2) { stop(); announce("stopped"); onStopped?.(); return; }\n'
			+ '        if (status === 1) { if (!presented) { presented = true; announce("ready"); onPresented?.(); } onFrame?.(exports); }\n'
			+ '        const delay = canSleep && host.haxeonWakeSupported ? wakeDelay() : 0;\n'
			+ '        if (woken || delay <= 0) frame = requestAnimationFrame(advance);\n'
			+ '        else if (Number.isFinite(delay)) timer = setTimeout(advance, Math.min(delay * 1000, 2147483647));\n'
			+ '      } catch (error) {\n'
			+ '        stop();\n'
			+ '        if (error instanceof HaxeonExit && error.code === 0) { announce("stopped"); onStopped?.(); return; }\n'
			+ '        announce("failed"); if (onError) onError(reported(exports, error)); else throw reported(exports, error);\n'
			+ '      } finally { ticking = false; }\n'
			+ '    }\n'
			+ '    if (canSleep) host.haxeonWake = wake;\n'
			+ '    frame = requestAnimationFrame(advance);\n'
			+ '  }\n'
			+ '  function queryArguments(search = typeof location === "undefined" ? "" : location.search) {\n'
			+ '    return [...new URLSearchParams(search)].map(([n, v]) => v === "" ? `--\${n}` : `--\${n}=\${v}`);\n'
			+ '  }\n'
			+ '  async function mountApp(module, canvas, callbacks) {\n'
			+ '    try { return await loadAndRun(module, canvas, callbacks); } catch (error) { announce("failed"); throw error; }\n'
			+ '  }\n'
			+ '  async function loadAndRun(module, canvas, callbacks) {\n'
			+ '    const inWorker = typeof document === "undefined";\n'
			+ '    const hostUrl = new URL("./host/host.js", inWorker ? location.href : document.baseURI);\n'
			+ '    let memory;\n'
			+ '    const emscripten = await new Promise((resolve, reject) => {\n'
			+ '      globalThis.Module = {\n'
			+ '        canvas,\n'
			+ '        instantiateWasm(imports, receiveInstance) {\n'
			+ '          instantiateEmscripten(new URL("host.wasm", hostUrl), imports).then(r => { memory = r.memory; receiveInstance(r.instance); }).catch(reject);\n'
			+ '          return {};\n'
			+ '        },\n'
			+ '        onRuntimeInitialized() { resolve(globalThis.Module); },\n'
			+ '        onAbort(reason) { reject(new Error(reason)); }\n'
			+ '      };\n'
			+ '      if (inWorker) { importScripts(hostUrl.href); return; }\n'
			+ '      const script = document.createElement("script"); script.src = hostUrl;\n'
			+ '      script.onerror = () => reject(new Error(`Could not load the app\'s native host (\${hostUrl})`));\n'
			+ '      document.head.append(script);\n'
			+ '    });\n'
			+ '    callbacks?.onHost?.(emscripten);\n'
			+ '    const contract = emscriptenContract(emscripten, memory);\n'
			+ '    const guest = await instantiate(module, {emscripten, memory, contract, args: queryArguments()});\n'
			+ '    try { guest.exports.main(); } catch (error) {\n'
			+ '      if (!(error instanceof HaxeonExit && error.code === 0)) throw reported(guest.exports, error);\n'
			+ '      announce("stopped"); callbacks?.onStopped?.(); return guest.exports;\n'
			+ '    }\n'
			+ '    runApp(guest.exports, callbacks, emscripten);\n'
			+ '    return guest.exports;\n'
			+ '  }\n';
}
