// Host side of a Haxeon Wasm guest (wasm32 or wasm-gc) that shares linear memory with an Emscripten module.
//
// The guest imports only C-ABI functions: the host services in HaxeonHost.hxi, scalar runtime services
// ("std" and math), and the C functions of the libraries it binds through HXI. This script implements the
// first two and forwards the rest to the Emscripten module's exports, so a page never depends on how either
// backend lays out Haxe values. Load it as a classic script; it defines the global HaxeonWasmHost.
"use strict";

var HaxeonWasmHost = (() => {
  /**
   * Thrown from the guest's Sys.exit, carrying its status as `code`. It unwinds the guest, which is how a Wasm program
   * stops running: instantiate's caller catches it where it would otherwise see main return. Haxe's own try/catch in the
   * guest never sees it, because the guest catches only its own exception tag.
   */
  class HaxeonExit extends Error {
    constructor(code) {
      super(`Sys.exit(${code})`);
      this.name = "HaxeonExit";
      this.code = code;
    }
  }

  /**
   * The Wasm frames of the stack now running, innermost first, each the function's name from the module's name section
   * (`wasm-function[N]` for one without): the guest's stack, for a guest compiled with `--wasm-host-stacks`. Engines write
   * a frame as V8's `at NAME (wasm://...:wasm-function[N]:0x...)` or Firefox's `NAME@...:wasm-function[N]:0x...`.
   */
  function wasmFrames() {
    const limit = Error.stackTraceLimit;
    Error.stackTraceLimit = 1000;
    const stack = String(new Error().stack);
    Error.stackTraceLimit = limit;
    const frames = [];
    for (const line of stack.split("\n")) {
      const index = /wasm-function\[\d+\]/.exec(line);
      if (!index) continue;
      const named = /^\s*at (.+?) \(/.exec(line) ?? /^([^@\s]+)@/.exec(line);
      frames.push(named ? named[1] : index[0]);
    }
    return frames;
  }

  /**
   * What HashLink prints for an exception that escaped the guest: "Uncaught exception: " and the text of the value thrown
   * (runtime.wasm.Uncaught, compiled into every guest), or null when `error` is not the guest's exception.
   */
  function uncaughtText(exports, error) {
    const tag = exports && exports.__haxeon_exception, text = exports && exports["runtime.wasm.Uncaught.text"];
    if (!(error instanceof WebAssembly.Exception) || !tag || !error.is(tag) || typeof text !== "function") return null;
    const thrown = error.getArg(tag, 0);
    // A null string is 0 from a wasm32 guest and null from a wasm-gc one.
    const isNull = value => value === null || value === 0;
    let value = text(thrown);
    // Uncaught does not know HostError, which is not an Exception; the guest exports its text when it includes it.
    if (isNull(value)) value = exports["runtime.wasm.HostError.text"]?.(thrown) ?? null;
    if (isNull(value)) return "Uncaught exception";
    const read = text => {
      const length = exports["runtime.wasm.Uncaught.byteLength"](text), bytes = new Uint8Array(length);
      for (let index = 0; index < length; index++) bytes[index] = exports["runtime.wasm.Uncaught.byteAt"](text, index);
      return new TextDecoder().decode(bytes);
    };
    // A guest with host stacks (--wasm-host-stacks) also gives the stack's lines, "\n  at <frame>" each.
    const stack = exports["runtime.wasm.UncaughtStack.text"];
    return "Uncaught exception: " + read(value) + (typeof stack === "function" ? read(stack(thrown)) : "");
  }

  /** `error` as a JavaScript Error naming what the guest threw, when it is the guest's exception; else `error` itself. */
  function reported(exports, error) {
    const text = uncaughtText(exports, error);
    return text === null ? error : new Error(text, {cause: error});
  }

  const CONTRACT_FIELDS = ["version", "pageSize", "hostBase", "hostLimit", "guestBase", "guestLimit", "memorySize"];

  /**
   * The runtime's scalar services a guest imports from "haxeon_runtime" (math and the monotonic clock): they use no
   * memory, so any host gives them as they are, a test harness included.
   */
  function scalarRuntime() {
    return {
      __sys_monotonic_time: () => performance.now() / 1000,
      __math_ceil: Math.ceil, __math_floor: Math.floor, __math_round: Math.round,
      __math_is_nan: Number.isNaN,
      __math_fmod: (left, right) => left % right, __math_pow: Math.pow, __math_sqrt: Math.sqrt,
      __math_sin: Math.sin, __math_cos: Math.cos, __math_tan: Math.tan, __math_atan2: Math.atan2,
      __math_log: Math.log, __math_exp: Math.exp, __math_abs: Math.abs, __math_min: Math.min, __math_max: Math.max
    };
  }

  /** The guest's linear-memory contract (the haxeon.memory.contract custom section), or null without one. */
  function memoryContract(module) {
    const sections = WebAssembly.Module.customSections(module, "haxeon.memory.contract");
    if (sections.length === 0) return null;
    const view = new DataView(sections[0]);
    return {
      version: view.getUint8(3), pageSize: view.getUint32(4, true), hostBase: view.getUint32(8, true),
      hostLimit: view.getUint32(12, true), guestBase: view.getUint32(16, true),
      guestLimit: view.getUint32(20, true), memorySize: view.getUint32(24, true)
    };
  }

  /**
   * Under Node, process.stdout or process.stderr (`name`) as a sink of the guest's bytes; null elsewhere. As with
   * console.log, which this stands in for, a reader that has gone away is not an error. The stream is taken at the first
   * write: Node makes each one when it is first read, which for a pipe costs several milliseconds of startup that a
   * program writing nothing to it should not pay.
   */
  function nodeStream(name) {
    const node = typeof process === "object" && process !== null && process.versions?.node;
    // `in` does not make the stream.
    if (!node || !(name in process)) return null;
    let stream = null;
    const ignore = () => {};
    const expectError = () => {
      if (stream.listenerCount("error") === 0) stream.once("error", ignore);
    };
    const written = error => {
      if (error) expectError();
    };
    return bytes => {
      stream ??= process[name];
      expectError();
      try {
        // A copy: a stream may hold the bytes after the guest has reused their memory.
        stream.write(bytes.slice(), written);
      } finally {
        stream.removeListener("error", ignore);
      }
    };
  }

  /**
   * Instantiates a guest module.
   *   emscripten  the initialized Emscripten Module whose memory, function table and C exports the guest uses
   *   memory      that module's WebAssembly.Memory
   *   contract    the host's memory contract; the guest's must match it field for field
   *   print       receives each complete line the guest prints (default console.log). Under Node, without it, the
   *               guest's bytes go to process.stdout as they are written, neither decoded nor split into lines
   *   printError  receives each stderr line (default console.error, or process.stderr's bytes as with print); stream
   *               flush emits partial lines, and ends an unterminated one written as bytes
   *   write       receives the bytes the guest writes to stdout as it writes them, instead of print's lines: a
   *               synchronous sink for a program that writes much before it yields. writeError is stderr's. The
   *               Uint8Array is the guest's memory, valid only during the call: copy it (slice) to keep it
   *   args        the strings the guest's Sys.args() returns (default none); a wasm32 guest that reads them needs allocate
   *   wrap        optional (module, name, fn) => fn applied to each forwarded C function, e.g. to time calls
   *   allocate    optional size => address of shared memory for native arenas and host errors, with release(address);
   *   release     both default to the Emscripten module's malloc and free when it exports them
   * Returns {instance, exports, unavailable, flush}, where unavailable lists the import modules the host could not
   * provide and flush() emits both streams' partial lines. Calling one of their functions throws runtime.wasm.HostError into the guest, which Haxe code catches
   * like its own exceptions; a guest without exceptions gets a JavaScript Error, which stops it.
   */
  async function instantiate(source, {emscripten, memory, contract, print, printError, write, writeError,
      wrap = null, args = [], allocate = emscripten && emscripten._malloc, release = emscripten && emscripten._free}) {
    const module = source instanceof WebAssembly.Module ? source
      : await WebAssembly.compileStreaming(source instanceof Response || source instanceof Promise ? source : fetch(source));
    const guestContract = memoryContract(module);
    if (contract && guestContract) {
      if (contract.version === 2 && guestContract.version === 1)
        throw new Error("guest requires partitioned linear memory (contract v1), but host uses host-managed memory (contract v2)");
      if (contract.version === 1 && guestContract.version === 1) {
        for (const field of CONTRACT_FIELDS)
          if (guestContract[field] !== contract[field])
            throw new Error(`guest and host memory contracts differ in ${field}`);
      } else if (guestContract.version === 2) {
        if (guestContract.pageSize !== contract.pageSize)
          throw new Error("guest and host memory contracts differ in pageSize");
        if (contract.version === 2 && guestContract.memorySize !== contract.memorySize)
          throw new Error("guest and host memory contracts differ in memorySize");
      } else {
        throw new Error(`unsupported guest memory contract version ${guestContract.version}`);
      }
    }
    let exports = null;
    // A stream with a byte sink, or with no line callback, takes bytes where it can; `open` says its last byte did not
    // end a line.
    const streams = [write ?? (print === undefined ? nodeStream("stdout") : null),
      writeError ?? (printError === undefined ? nodeStream("stderr") : null)];
    const open = [false, false];
    const pending = ["", ""], sinks = [print ?? (line => console.log(line)), printError ?? (line => console.error(line))];
    const decoder = new TextDecoder();
    // Output split into lines is decoded as a stream, so a character may be split between two writes.
    const outputDecoders = [new TextDecoder("utf-8", {ignoreBOM: true}), new TextDecoder("utf-8", {ignoreBOM: true})];
    // The bytes of the NUL-terminated string at `pointer`, in place.
    const cBytes = pointer => {
      const bytes = new Uint8Array(memory.buffer), start = pointer >>> 0;
      if (start >= bytes.length) return bytes.subarray(0, 0);
      // An unterminated string ends with the memory.
      const end = bytes.indexOf(0, start);
      return bytes.subarray(start, end < 0 ? bytes.length : end);
    };
    // TextDecoder rejects SharedArrayBuffer-backed views, so shared memory is copied to a stable snapshot first;
    // other memory is decoded where it is.
    const decodable = bytes =>
      typeof SharedArrayBuffer !== "undefined" && bytes.buffer instanceof SharedArrayBuffer ? bytes.slice() : bytes;
    const cString = pointer => {
      const bytes = cBytes(pointer);
      return bytes.length === 0 ? "" : decoder.decode(decodable(bytes));
    };
    const addText = (stream, text) => {
      const lines = (pending[stream] + text).split("\n");
      pending[stream] = lines.pop();
      for (const line of lines) sinks[stream](line);
    };
    // Writes `bytes`, a view of the guest's memory, to stdout (stream 0) or stderr (1).
    const writeBytes = (bytes, stream) => {
      if (bytes.length === 0) return;
      const raw = streams[stream];
      if (raw) {
        open[stream] = bytes[bytes.length - 1] !== 10;
        raw(bytes);
      } else {
        addText(stream, outputDecoders[stream].decode(decodable(bytes), {stream: true}));
      }
    };
    const flushOutput = error => {
      const stream = error ? 1 : 0;
      if (open[stream]) {
        open[stream] = false;
        streams[stream](new Uint8Array([10]));
      }
      // A character the guest never finished decodes as U+FFFD.
      addText(stream, outputDecoders[stream].decode());
      if (pending[stream].length) {
        sinks[stream](pending[stream]);
        pending[stream] = "";
      }
    };
    const flush = () => {
      flushOutput(0);
      flushOutput(1);
    };
    let nextTimerId = 1;
    const timers = new Map();
    const imports = {
      env: {memory},
      haxeon_host: {
        print: pointer => writeBytes(cBytes(pointer), 0),
        write_bytes: (pointer, length, error) =>
          writeBytes(new Uint8Array(memory.buffer, pointer >>> 0, length >>> 0), error ? 1 : 0),
        flush_output: flushOutput,
        date_now: () => Date.now(),
        // JavaScript's offset is UTC minus local time; the guest's is local time minus UTC.
        date_timezone_offset: time => -new Date(time).getTimezoneOffset(),
        argument_count: () => args.length,
        argument: index => {
          if (!(index >= 0 && index < args.length)) return fail(`Argument ${index} is out of range`);
          return argumentAddress(index);
        },
        // Native code calls the table entry as a C function; it forwards to the guest's exported entry.
        callback_create: (entry, signature, id) => {
          if (typeof emscripten?.addFunction !== "function") return fail("The host does not provide native callbacks");
          const target = exports[cString(entry)];
          if (typeof target !== "function") return fail(`The guest does not export callback entry ${cString(entry)}`);
          return emscripten.addFunction((...args) => target(id, ...args), cString(signature));
        },
        callback_close: index => {
          if (typeof emscripten?.removeFunction !== "function") return fail("The host does not provide native callbacks");
          emscripten.removeFunction(index);
        },
        // The guest's stack, named, for a guest compiled with --wasm-host-stacks: the guest reads it a byte at a time.
        stack_capture: () => {
          stackBytes = encoder.encode(wasmFrames().join("\n"));
          return stackBytes.length;
        },
        stack_byte: index => stackBytes[index] ?? 0,
        // Cryptographically secure random bytes from Web Crypto (browsers and Node 22+).
        haxeon_host_random_bytes: (outPtr, len) => {
          const count = len >>> 0;
          if (count === 0) return 1;
          const cryptoObj = globalThis.crypto;
          if (!cryptoObj || typeof cryptoObj.getRandomValues !== "function") return 0;
          if (!memory) return 0;
          const start = outPtr >>> 0;
          const buffer = memory.buffer;
          if (start + count > buffer.byteLength) return 0;
          const isShared = typeof SharedArrayBuffer !== "undefined" && buffer instanceof SharedArrayBuffer;
          // Web Crypto getRandomValues has a 65536-byte per-call quota.
          const MAX_CHUNK = 65536;
          for (let offset = 0; offset < count; offset += MAX_CHUNK) {
            const chunk = Math.min(MAX_CHUNK, count - offset);
            if (isShared) {
              const tmp = new Uint8Array(chunk);
              cryptoObj.getRandomValues(tmp);
              new Uint8Array(buffer, start + offset, chunk).set(tmp);
            } else {
              cryptoObj.getRandomValues(new Uint8Array(buffer, start + offset, chunk));
            }
          }
          return 1;
        },
        // One-shot host timers backed by setTimeout/clearTimeout, dispatching back through Callbacks.invokeHost.
        haxeon_host_set_timeout: (delayMs, callbackId) => {
          const id = nextTimerId++;
          const handle = setTimeout(() => {
            timers.delete(id);
            const dispatch = exports && exports["runtime.wasm.Callbacks.invokeHost"];
            if (typeof dispatch === "function") dispatch(callbackId);
          }, Math.max(0, delayMs | 0));
          timers.set(id, handle);
          return id;
        },
        haxeon_host_clear_timeout: timerId => {
          const handle = timers.get(timerId);
          if (handle !== undefined) {
            timers.delete(timerId);
            clearTimeout(handle);
          }
        }
      },
      std: {
        sys_time: () => Date.now() / 1000,
        sys_cpu_time: () => performance.now() / 1000,
        sys_thread_cpu_time: () => performance.now() / 1000,
        // A wasm-gc guest may have no linear memory.
        sys_process_memory: () => memory ? memory.buffer.byteLength : 0,
        sys_getpid: () => 1,
        sys_sleep: () => {},
        sys_get_char: () => -1,
        sys_exit: code => {
          flush();
          throw new HaxeonExit(code);
        }
      },
      haxeon_runtime: Object.assign(scalarRuntime(), {
        native_alloc: size => {
          if (size <= 0) return fail("Native memory allocation size must be positive");
          if (typeof allocate !== "function") return fail("The host does not provide native memory allocation");
          const address = allocate(size);
          if (!address) return fail("Native memory allocation failed");
          return address;
        },
        native_free: address => {
          if (!address) return;
          if (typeof release !== "function") return fail("The host does not provide native memory release");
          release(address);
        }
      })
    };
    const encoder = new TextEncoder();
    let stackBytes = new Uint8Array(0);
    // Each argument is written once, NUL-terminated, where it stays while the guest runs.
    const argumentAddresses = [];
    const argumentAddress = index => {
      if (argumentAddresses[index] === undefined) {
        if (typeof allocate !== "function") return fail("The host does not provide memory for the program's arguments");
        const bytes = encoder.encode(String(args[index]) + "\0"), address = allocate(bytes.length) >>> 0;
        if (!address) return fail("Allocating the program's arguments failed");
        new Uint8Array(memory.buffer, address, bytes.length).set(bytes);
        argumentAddresses[index] = address;
      }
      return argumentAddresses[index];
    };
    // Throws `message` as a runtime.wasm.HostError with the guest's exception tag when it can.
    const fail = message => {
      const tag = exports && exports.__haxeon_exception, create = exports && exports["runtime.wasm.HostError.fromLinear"];
      if (tag && create && allocate && release) {
        const bytes = encoder.encode(message), address = allocate(bytes.length || 1);
        if (address) {
          let error;
          try {
            new Uint8Array(memory.buffer, address >>> 0, bytes.length).set(bytes);
            error = create(address, bytes.length);
          } finally {
            release(address);
          }
          throw new WebAssembly.Exception(tag, [error]);
        }
      }
      throw new Error(message);
    };
    const unavailable = new Set();
    for (const entry of WebAssembly.Module.imports(module)) {
      if (entry.kind !== "function" || imports[entry.module] && Object.hasOwn(imports[entry.module], entry.name)) continue;
      // A null-prototype table, so an import named like an Object.prototype member is not taken as provided.
      const table = imports[entry.module] ??= Object.create(null);
      const hosted = emscripten?.["_" + entry.name];
      if (typeof hosted === "function" && !["haxeon_host", "std", "haxeon_runtime"].includes(entry.module)) {
        table[entry.name] = wrap ? wrap(entry.module, entry.name, hosted) : hosted;
        continue;
      }
      unavailable.add(entry.module);
      table[entry.name] = () => fail(`${entry.module}.${entry.name} is not available in this build`);
    }
    const instance = await WebAssembly.instantiate(module, imports);
    exports = instance.exports;
    memory ??= exports.memory;
    return {instance, exports, unavailable: [...unavailable].sort(), flush};
  }

  /**
   * The memory contract the Emscripten host keeps with the guest (cmake/sdk/HaxeonWebHost.cmake), read from its
   * haxeon_memory_contract_* exports and checked:
   * - version 1 (partitioned, for wasm32): the host's bounded heap below the guest's linear memory, which runs to the
   *   end of fixed `hostMemory`;
   * - version 2 (host-managed, for wasm-gc): Emscripten's own native allocator with no fixed guest linear partition;
   *   `memorySize` is 0 for growable memory or a page-aligned maximum for bounded/shared memory.
   */
  function emscriptenContract(Module, hostMemory) {
    // The exports return i32, which reads as negative at and past 2 GiB.
    const contract = {
      version: Module["_haxeon_memory_contract_version"]() >>> 0,
      pageSize: Module["_haxeon_memory_contract_page_size"]() >>> 0,
      hostBase: Module["_haxeon_memory_contract_host_base"]() >>> 0,
      hostLimit: Module["_haxeon_memory_contract_host_limit"]() >>> 0,
      guestBase: Module["_haxeon_memory_contract_guest_base"]() >>> 0,
      guestLimit: Module["_haxeon_memory_contract_guest_limit"]() >>> 0,
      memorySize: Module["_haxeon_memory_contract_memory_size"]() >>> 0
    };
    const status = Module["_haxeon_memory_contract_status"]();
    if (contract.version === 1) {
      if (status !== 0)
        throw new Error("native heap crossed the Haxeon guest boundary");
      if (contract.hostBase !== 0 || contract.hostLimit !== contract.guestBase ||
          contract.guestBase >= contract.guestLimit || contract.guestLimit !== contract.memorySize ||
          contract.pageSize !== 65536 || contract.memorySize % contract.pageSize !== 0)
        throw new Error("native memory partition is invalid");
      if (!hostMemory || hostMemory.buffer.byteLength !== contract.memorySize)
        throw new Error("shared memory size does not match the Haxeon contract");
      return contract;
    }
    if (contract.version === 2) {
      if (status !== 0)
        throw new Error("native host memory initialization failed");
      if (contract.hostBase !== 0 || contract.hostLimit !== 0 ||
          contract.guestBase !== 0 || contract.guestLimit !== 0 ||
          contract.pageSize !== 65536 || contract.memorySize % contract.pageSize !== 0)
        throw new Error("host-managed memory contract is invalid");
      if (!hostMemory || (contract.memorySize !== 0 && hostMemory.buffer.byteLength > contract.memorySize))
        throw new Error("host memory does not satisfy the Haxeon contract");
      return contract;
    }
    throw new Error("unsupported memory contract version " + contract.version);
  }


  async function instantiateEmscripten(url, imports, onBytes = () => {}) {
    const response = await fetch(url);
    if (!response.ok)
      throw new Error(`Could not fetch ${url}: HTTP ${response.status}`);
    const bytes = await response.arrayBuffer();
    onBytes(bytes);
    const {instance} = await WebAssembly.instantiate(bytes, imports);
    const memory = Object.values(instance.exports).find(value => value instanceof WebAssembly.Memory)
      || (imports && imports.env && imports.env.memory instanceof WebAssembly.Memory ? imports.env.memory : null);
    return {instance, memory};
  }

  /**
   * Publishes the app's state ("ready", "stopped" or "failed") on the page's root element and, when the page is
   * embedded, to a same-origin parent, so an embedding page can reveal or replace the app without app-specific code.
   */
  function announce(state) {
    // In a Web Worker there is no page to mark: whoever owns the worker hears from the callbacks.
    if (typeof document === "undefined") return;
    document.documentElement.dataset.haxeonApp = state;
    if (window.parent !== window && location.origin !== "null")
      window.parent.postMessage({type: "haxeon-app", state}, location.origin);
  }

  /** Schedules the single platform loop registered by the guest's main. */
  function runApp(exports, {onPresented, onFrame, onStopped, onError, wakeOnDemand, frameStats} = {}, host) {
    const tick = exports["haxeon.platform.app.BrowserHost.tick"];
    if (typeof tick !== "function")
      throw new Error("The app is missing its platform tick export");
    const wakeDelay = exports["haxeon.platform.app.BrowserHost.wakeDelay"];
    const frameCount = exports["haxeon.platform.app.BrowserHost.frameCount"];
    // Older hosts and apps that rely on continuous polling keep the animation-frame loop.
    const canSleep = wakeOnDemand && host && typeof wakeDelay === "function";
    let presented = false;
    let active = true;
    let ticking = false;
    let woken = false;
    let frame = null;
    let timer = null;
    if (frameStats) Object.assign(frameStats, {ticks: 0, submissions: 0, presentations: 0});

    function wake() {
      if (!active) return;
      if (ticking) {
        woken = true;
        return;
      }
      if (frame !== null) return;
      if (timer !== null) {
        clearTimeout(timer);
        timer = null;
      }
      // Coalesce input and native callbacks to the next animation frame so
      // high-rate pointer/wheel events render at most once per display vsync.
      frame = requestAnimationFrame(advance);
    }

    function stop() {
      active = false;
      if (canSleep && host.haxeonWake === wake) delete host.haxeonWake;
    }

    function advance() {
      frame = timer = null;
      ticking = true;
      woken = false;
      try {
        const status = tick();
        if (frameStats) {
          frameStats.ticks++;
          if (status !== 2 && typeof frameCount === "function") {
            frameStats.submissions = frameCount(false);
            frameStats.presentations = frameCount(true);
          }
        }
        if (status === 2) {
          stop();
          announce("stopped");
          onStopped?.();
          return;
        }
        if (status === 1) {
          if (!presented) {
            presented = true;
            announce("ready");
            onPresented?.();
          }
          onFrame?.(exports);
        }
        const delay = canSleep && host.haxeonWakeSupported ? wakeDelay() : 0;
        if (woken || delay <= 0) frame = requestAnimationFrame(advance);
        else if (Number.isFinite(delay)) timer = setTimeout(advance, Math.min(delay * 1000, 2147483647));
      } catch (error) {
        stop();
        // Sys.exit(0) is the app stopping itself.
        if (error instanceof HaxeonExit && error.code === 0) {
          announce("stopped");
          onStopped?.();
          return;
        }
        announce("failed");
        if (onError) onError(reported(exports, error));
        else throw reported(exports, error);
      } finally {
        ticking = false;
      }
    }
    if (canSleep) host.haxeonWake = wake;
    frame = requestAnimationFrame(advance);
  }

  /**
   * The page's launch arguments, from its query: `?name=value` is `--name=value`, and `?name` is `--name`, so a page
   * passes the switches a desktop launch takes on its command line.
   */
  function queryArguments(search = typeof location === "undefined" ? "" : location.search) {
    return [...new URLSearchParams(search)].map(([name, value]) => value === "" ? `--${name}` : `--${name}=${value}`);
  }

  /**
   * Loads the page's native host (`host/host.js` and `host/host.wasm` beside the page: the SDK's prebuilt host or the one the
   * app's web runner builds) and starts a managed app on `canvas`: the guest `module` instantiated against the host's memory,
   * contract and exports, its main run, then its platform loop (runApp, which takes `callbacks`; `callbacks.onHost`, when
   * given, gets the native host before the program starts). Also runs in a Web Worker, with an OffscreenCanvas.
   */
  async function mountApp(module, canvas, callbacks) {
    try {
      return await loadAndRun(module, canvas, callbacks);
    } catch (error) {
      announce("failed");
      throw error;
    }
  }

  async function loadAndRun(module, canvas, callbacks) {
    const inWorker = typeof document === "undefined";
    const hostUrl = new URL("./host/host.js", inWorker ? location.href : document.baseURI);
    let memory;
    const emscripten = await new Promise((resolve, reject) => {
      globalThis.Module = {
        canvas,
        instantiateWasm(imports, receiveInstance) {
          instantiateEmscripten(new URL("host.wasm", hostUrl), imports)
            .then(result => {
              memory = result.memory;
              receiveInstance(result.instance);
            }).catch(reject);
          return {};
        },
        onRuntimeInitialized() { resolve(globalThis.Module); },
        onAbort(reason) { reject(new Error(reason)); }
      };
      if (inWorker) {
        importScripts(hostUrl.href);
        return;
      }
      const script = document.createElement("script");
      script.src = hostUrl;
      script.onerror = () => reject(new Error(`Could not load the app's native host (${hostUrl})`));
      document.head.append(script);
    });
    callbacks?.onHost?.(emscripten);
    const contract = emscriptenContract(emscripten, memory);
    const guest = await instantiate(module, {emscripten, memory, contract, args: queryArguments()});
    try {
      guest.exports.main();
    } catch (error) {
      if (!(error instanceof HaxeonExit && error.code === 0)) throw reported(guest.exports, error);
      announce("stopped");
      callbacks?.onStopped?.();
      return guest.exports;
    }
    runApp(guest.exports, callbacks, emscripten);
    return guest.exports;
  }

  return {instantiate, scalarRuntime, memoryContract, emscriptenContract, instantiateEmscripten, runApp, mountApp,
    queryArguments, uncaughtText, HaxeonExit};
})();
