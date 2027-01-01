"use strict";

// The AOT debug launch (src/aotDebug.ts) and the debug providers (src/debug.ts) over a stand-in for the "vscode" module, from
// the compiled dist/.

const assert = require("node:assert/strict");
const fs = require("node:fs");
const Module = require("node:module");
const os = require("node:os");
const path = require("node:path");

const dist = path.join(__dirname, "..", "dist");
const aot = require(path.join(dist, "aotDebug.js"));

const tests = [];
const test = (name, fn) => tests.push({name, fn});

// ---- choosing the native debugger ------------------------------------------------------------------------------------

function probes({platform = "linux", programs = {}, gdbVersion = "15.1", cppTools = false} = {}) {
  return {
    platform,
    hasCppTools: cppTools,
    find: name => programs[name],
    async output(command) {
      if (command === "xcrun") return programs.xcrun;
      return gdbVersion === null ? undefined : `haxeon-gdb ${gdbVersion}\n`;
    }
  };
}

test("auto prefers lldb-dap to gdb, by any of its names", async () => {
  const both = {"lldb-dap-18": "/usr/bin/lldb-dap-18", gdb: "/usr/bin/gdb"};
  assert.deepEqual(await aot.selectDebugger("auto", undefined, probes({programs: both})),
    {kind: "lldb", command: "/usr/bin/lldb-dap-18"});
  assert.deepEqual(await aot.selectDebugger("gdb", undefined, probes({programs: both})),
    {kind: "gdb", command: "/usr/bin/gdb", gdbMajor: 15});
});

test("auto falls back to gdb, and macOS asks Xcode for lldb-dap", async () => {
  assert.equal((await aot.selectDebugger("auto", undefined, probes({programs: {gdb: "/usr/bin/gdb"}}))).kind, "gdb");
  const xcode = await aot.selectDebugger("auto", undefined,
    probes({platform: "darwin", programs: {xcrun: "/Xcode/usr/bin/lldb-dap\n"}}));
  assert.deepEqual(xcode, {kind: "lldb", command: "/Xcode/usr/bin/lldb-dap"});
});

test("Windows uses the Visual Studio debugger when the C/C++ extension is there", async () => {
  assert.deepEqual(await aot.selectDebugger("auto", undefined, probes({platform: "win32", cppTools: true})), {kind: "vsdbg"});
  await assert.rejects(aot.selectDebugger("auto", undefined, probes({platform: "win32"})), /ms-vscode\.cpptools/);
  await assert.rejects(aot.selectDebugger("vsdbg", undefined, probes({platform: "linux"})), /Windows only/);
});

test("debuggerPath names the debugger, and its name says which it is", async () => {
  assert.deepEqual(await aot.selectDebugger("auto", "/opt/gdb-16", probes({gdbVersion: "16.2"})),
    {kind: "gdb", command: "/opt/gdb-16", gdbMajor: 16});
  assert.deepEqual(await aot.selectDebugger("auto", "/opt/llvm/bin/lldb-dap", probes()),
    {kind: "lldb", command: "/opt/llvm/bin/lldb-dap"});
});

test("no usable debugger says what to install", async () => {
  await assert.rejects(aot.selectDebugger("auto", undefined, probes()), /No native debugger found on PATH.*lldb-dap.*gdb 14/s);
  await assert.rejects(aot.selectDebugger("lldb", undefined, probes({programs: {gdb: "/usr/bin/gdb"}})), /No lldb-dap/);
  await assert.rejects(aot.selectDebugger("gdb", undefined, probes({programs: {gdb: "/usr/bin/gdb"}, gdbVersion: "12.1"})),
    /gdb 14 or newer/);
  await assert.rejects(aot.selectDebugger("gdb", undefined, probes({programs: {gdb: "/usr/bin/gdb"}, gdbVersion: null})),
    /built with Python/);
  await assert.rejects(aot.selectDebugger("windbg", undefined, probes()), /Unknown "nativeDebugger"/);
});

// ---- what the adapters are told --------------------------------------------------------------------------------------

const target = {
  name: "Launch",
  program: "/work/app/build/linux-debug/bin/app",
  cwd: "/work/app",
  args: ["one"],
  env: {A: "1", B: "x=y"},
  stopOnEntry: false,
  scripts: aot.debugScriptsIn("/sdk with space/share/debug"),
  sourceRoots: ["/work/app/src", "/sdk with space/stdlib"],
  initCommands: []
};

test("gdb sources the printers and searches the source roots, first root first", () => {
  assert.deepEqual(aot.gdbArguments(target), [
    "-q", "-i=dap",
    "-iex", `source ${path.join("/sdk with space/share/debug", "haxeon_gdb.py")}`,
    "-iex", "directory \"/sdk with space/stdlib\"",
    "-iex", "directory \"/work/app/src\""
  ]);
  assert.deepEqual(aot.adapterLaunchArguments("gdb", target), {
    program: target.program, cwd: "/work/app", args: ["one"], env: target.env, stopAtBeginningOfMainSubprogram: false
  });
});

test("gdb before 16 takes a program with a space quoted", () => {
  const spaced = {...target, program: "/work/my app/bin/app"};
  assert.equal(aot.adapterLaunchArguments("gdb", spaced, 15).program, "\"/work/my app/bin/app\"");
  assert.equal(aot.adapterLaunchArguments("gdb", spaced, 16).program, "/work/my app/bin/app");
});

test("lldb-dap imports the printers and maps the build directory to the source roots", () => {
  const launch = aot.adapterLaunchArguments("lldb", {...target, stopOnEntry: true, initCommands: ["settings show"]});
  assert.deepEqual(launch.env, ["A=1", "B=x=y"]);
  assert.equal(launch.stopOnEntry, true);
  assert.deepEqual(launch.initCommands, [
    `command script import "${path.join("/sdk with space/share/debug", "haxeon_lldb.py")}"`,
    "settings append target.source-map \"/work/app/build/linux-debug\" \"/work/app/src\"",
    "settings append target.source-map \"/work/app/build/linux-debug\" \"/sdk with space/stdlib\"",
    "settings show"
  ]);
});

test("the Visual Studio debugger is given the natvis", () => {
  const configuration = aot.vsdbgConfiguration(target);
  assert.equal(configuration.type, "cppvsdbg");
  assert.equal(configuration.visualizerFile, path.join("/sdk with space/share/debug", "haxeon.natvis"));
  assert.deepEqual(configuration.environment, [{name: "A", value: "1"}, {name: "B", value: "x=y"}]);
  assert.deepEqual(configuration.sourceFileMap, {"/work/app/build/linux-debug": "/work/app/src"});
});

test("launch waits for configurationDone", () => {
  const order = new aot.DeferredLaunch();
  const request = command => ({type: "request", command});
  assert.deepEqual(order.push(request("initialize")), [request("initialize")]);
  assert.deepEqual(order.push(request("launch")), []);
  assert.deepEqual(order.push(request("setBreakpoints")), [request("setBreakpoints")]);
  assert.deepEqual(order.push(request("configurationDone")), [request("configurationDone"), request("launch")]);
  // A client that configured first is not held up.
  assert.deepEqual(order.push(request("launch")), [request("launch")]);
});

// ---- finding the SDK's scripts and a built program -------------------------------------------------------------------

function temporary(fn) {
  const directory = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "haxeon-aot-test-")));
  return Promise.resolve(fn(directory)).finally(() => fs.rmSync(directory, {recursive: true, force: true}));
}

function write(file, text = "", mode = 0o644) {
  fs.mkdirSync(path.dirname(file), {recursive: true});
  fs.writeFileSync(file, text, {mode});
}

test("the scripts are found by HAXEON_SDK, the command's SDK, a checkout's and a workspace's", () => temporary(root => {
  const release = path.join(root, "release"), checkout = path.join(root, "checkout"), workspace = path.join(root, "work");
  for (const sdk of [release, path.join(checkout, "out", "sdk"), path.join(workspace, "out", "sdk")]) {
    write(path.join(sdk, "share", "debug", "haxeon_gdb.py"));
  }
  write(path.join(release, "bin", "haxeon"), "", 0o755);
  write(path.join(checkout, "scripts", "haxeon"), "", 0o755);
  const debug = sdk => path.join(sdk, "share", "debug");
  assert.equal(aot.findDebugScriptsDirectory(path.join(release, "bin", "haxeon"), [], {}), debug(release));
  assert.equal(aot.findDebugScriptsDirectory(path.join(checkout, "scripts", "haxeon"), [], {}),
    debug(path.join(checkout, "out", "sdk")));
  assert.equal(aot.findDebugScriptsDirectory(undefined, [workspace], {}), debug(path.join(workspace, "out", "sdk")));
  assert.equal(aot.findDebugScriptsDirectory(path.join(checkout, "scripts", "haxeon"), [], {HAXEON_SDK: release}),
    debug(release));
  assert.equal(aot.findDebugScriptsDirectory(undefined, [root], {}), undefined);
}));

test("noBuild takes the one executable of the debug build", () => temporary(root => {
  const linux = process.platform !== "win32";
  const platform = linux ? "linux" : "win32";
  const bin = path.join(root, "build", linux ? "linux-debug" : "windows-debug", "bin");
  assert.throws(() => aot.builtExecutable(root, platform), /haxeon build --aot/);
  const program = path.join(bin, linux ? "app" : "app.exe");
  write(program, "", 0o755);
  write(path.join(bin, "libshipped.so"), "", 0o755);
  assert.equal(aot.builtExecutable(root, platform), program);
}));

// ---- the debug providers ---------------------------------------------------------------------------------------------

/** Loads dist/debug.js against a `vscode` that records what the providers do, and returns them. */
function providers({cli = "haxeon", cppTools = false} = {}) {
  const seen = {errors: [], started: []};
  class Executable { constructor(command, args) { Object.assign(this, {command, args}); } }
  class Inline { constructor(implementation) { this.implementation = implementation; } }
  class Emitter { constructor() { this.event = () => {}; } fire() {} dispose() {} }
  const vscode = {
    window: {
      activeTextEditor: undefined,
      showErrorMessage: message => { seen.errors.push(message); },
      createOutputChannel: () => ({append() {}, clear() {}, show() {}, dispose() {}}),
      withProgress: (_options, task) => Promise.resolve(task({}, {onCancellationRequested() {}}))
    },
    workspace: {workspaceFolders: [], getConfiguration: () => ({get: () => cli})},
    extensions: {getExtension: () => cppTools ? {} : undefined},
    debug: {
      registerDebugConfigurationProvider: (_type, provider, trigger) => { if (!trigger) seen.provider = provider; },
      registerDebugAdapterDescriptorFactory: (_type, factory) => { seen.factory = factory; },
      startDebugging: async (_folder, configuration) => { seen.started.push(configuration); return true; }
    },
    DebugAdapterExecutable: Executable,
    DebugAdapterInlineImplementation: Inline,
    EventEmitter: Emitter,
    ProgressLocation: {Notification: 15},
    DebugConfigurationProviderTriggerKind: {Dynamic: 2}
  };
  const load = Module._load;
  Module._load = function (request, ...rest) {
    return request === "vscode" ? vscode : load.call(this, request, ...rest);
  };
  try {
    delete require.cache[require.resolve(path.join(dist, "debug.js"))];
    require(path.join(dist, "debug.js")).registerDebugger({subscriptions: []});
  } finally {
    Module._load = load;
  }
  return {...seen, seen, Executable, Inline};
}

function project(root) {
  write(path.join(root, "haxeon.toml"), "version = 1\n");
  write(path.join(root, "src", "Main.hx"));
}

test("a HashLink launch or attach is resolved unchanged and starts haxeon debug-adapter", () => temporary(async root => {
  project(root);
  const cli = path.join(root, "bin", "haxeon");
  write(cli, "#!/bin/sh\n", 0o755);
  const {provider, factory, seen, Executable} = providers({cli});
  for (const backend of [undefined, "hl"]) {
    const configuration = {type: "haxeon", request: "launch", name: "x", cwd: root, ...(backend ? {backend} : {})};
    const resolved = await provider.resolveDebugConfigurationWithSubstitutedVariables(undefined, {...configuration});
    if (process.arch === "x64") {
      assert.deepEqual(resolved, configuration);
    }
    const descriptor = factory.createDebugAdapterDescriptor({configuration});
    assert.ok(descriptor instanceof Executable);
    assert.deepEqual([descriptor.command, descriptor.args], [cli, ["debug-adapter"]]);
  }
  const attach = {type: "haxeon", request: "attach", name: "a", cwd: root, port: 6112};
  assert.deepEqual(factory.createDebugAdapterDescriptor({configuration: attach}).args, ["debug-adapter"]);
  assert.deepEqual(seen.started, []);
}));

test("an AOT launch of a built program uses gdb with the SDK's printers", () => temporary(async root => {
  if (process.platform !== "linux") return;
  project(root);
  const sdk = path.join(root, "sdk");
  const cli = path.join(sdk, "bin", "haxeon");
  write(cli, "#!/bin/sh\n", 0o755);
  write(path.join(sdk, "share", "debug", "haxeon_gdb.py"));
  write(path.join(root, "app"), "", 0o755);
  const gdb = path.join(root, "tools", "gdb");
  write(gdb, "#!/bin/sh\necho 'haxeon-gdb 15.1'\n", 0o755);
  const {provider, factory, seen, Inline, Executable} = providers({cli});
  const saved = process.env.HAXEON_SDK;
  delete process.env.HAXEON_SDK;
  try {
    const configuration = {type: "haxeon", request: "launch", name: "x", cwd: root, backend: "aot", nativeDebugger: "gdb",
      debuggerPath: gdb, program: "app", args: ["1"], env: {EXTRA: "yes"}};
    const resolved = await provider.resolveDebugConfigurationWithSubstitutedVariables(undefined, configuration);
    assert.deepEqual(seen.errors, []);
    assert.equal(resolved.program, path.join(root, "app"));
    assert.equal(resolved.env.EXTRA, "yes");
    assert.equal(resolved.haxeonAdapter.args[3], `source ${path.join(sdk, "share", "debug", "haxeon_gdb.py")}`);
    // gdb 15 starts the program as soon as it is asked to, so the extension orders its requests itself.
    const descriptor = factory.createDebugAdapterDescriptor({configuration: resolved});
    assert.ok(descriptor instanceof Inline);
    descriptor.implementation.dispose();
    resolved.haxeonAdapter.choice.gdbMajor = 16;
    assert.ok(factory.createDebugAdapterDescriptor({configuration: resolved}) instanceof Executable);
  } finally {
    if (saved !== undefined) process.env.HAXEON_SDK = saved;
  }
}));

test("an AOT launch reports why it cannot start, and an unknown backend is refused", () => temporary(async root => {
  project(root);
  const {provider, seen} = providers();
  const resolve = extra => provider.resolveDebugConfigurationWithSubstitutedVariables(undefined,
    {type: "haxeon", request: "launch", name: "x", cwd: root, ...extra});
  assert.equal(await resolve({backend: "aot", nativeDebugger: "gdb", debuggerPath: path.join(root, "none")}), undefined);
  assert.match(seen.errors.pop(), /cannot run as a debug adapter/);
  assert.equal(await resolve({backend: "jit"}), undefined);
  assert.match(seen.errors.pop(), /Unknown debug backend/);
  assert.equal(await resolve({backend: "aot", request: "attach"}), undefined);
  assert.match(seen.errors.pop(), /does not attach/);
}));

// ---- Windows ---------------------------------------------------------------------------------------------------------

const windowsTarget = {
  ...target,
  platform: "win32",
  program: "C:\\work\\my app\\build\\windows-debug\\bin\\app.exe",
  cwd: "C:\\work\\my app",
  scripts: aot.debugScriptsIn("C:\\sdk\\share\\debug", "win32"),
  sourceRoots: ["C:\\work\\my app\\src", "C:\\sdk\\stdlib"]
};

test("the Visual Studio debugger is configured with Windows paths as they are", () => {
  const configuration = aot.vsdbgConfiguration(windowsTarget);
  assert.equal(configuration.visualizerFile, "C:\\sdk\\share\\debug\\haxeon.natvis");
  assert.equal(configuration.program, windowsTarget.program);
  assert.deepEqual(configuration.sourceFileMap, {"C:\\work\\my app\\build\\windows-debug": "C:\\work\\my app\\src"});
  // cppdbg's, not in cppvsdbg's schema.
  assert.ok(!("showDisplayString" in configuration));
});

test("gdb on Windows is given no backslash to read as an escape", () => {
  assert.deepEqual(aot.gdbArguments(windowsTarget), [
    "-q", "-i=dap",
    "-iex", "source C:/sdk/share/debug/haxeon_gdb.py",
    "-iex", "directory \"C:/sdk/stdlib\"",
    "-iex", "directory \"C:/work/my app/src\""
  ]);
  const old = aot.adapterLaunchArguments("gdb", windowsTarget, 15);
  assert.equal(old.program, "\"C:/work/my app/build/windows-debug/bin/app.exe\"");
  assert.equal(old.cwd, "C:/work/my app");
  // "file" drops the backslashes of an unquoted path too.
  const plain = {...windowsTarget, program: "C:\\work\\app\\app.exe"};
  assert.equal(aot.adapterLaunchArguments("gdb", plain, 15).program, "C:/work/app/app.exe");
  assert.equal(aot.adapterLaunchArguments("gdb", windowsTarget, 16).program,
    "C:/work/my app/build/windows-debug/bin/app.exe");
});

test("lldb-dap on Windows is given \"/\" in its commands", () => {
  const launch = aot.adapterLaunchArguments("lldb", windowsTarget);
  assert.equal(launch.program, windowsTarget.program);
  assert.deepEqual(launch.initCommands, [
    "command script import \"C:/sdk/share/debug/haxeon_lldb.py\"",
    "settings append target.source-map \"C:/work/my app/build/windows-debug\" \"C:/work/my app/src\"",
    "settings append target.source-map \"C:/work/my app/build/windows-debug\" \"C:/sdk/stdlib\""
  ]);
});

test("Windows takes the debugger asked for, and falls back when there is no C/C++ extension", async () => {
  const programs = {"lldb-dap": "C:\\LLVM\\bin\\lldb-dap.exe", gdb: "C:\\mingw\\bin\\gdb.exe"};
  const windows = options => probes({platform: "win32", programs, ...options});
  assert.deepEqual(await aot.selectDebugger("cppvsdbg", undefined, windows({cppTools: true})), {kind: "vsdbg"});
  assert.equal((await aot.selectDebugger("lldb", undefined, windows({cppTools: true}))).command, programs["lldb-dap"]);
  assert.equal((await aot.selectDebugger("gdb", undefined, windows({cppTools: true}))).command, programs.gdb);
  assert.equal((await aot.selectDebugger("auto", undefined, windows())).kind, "lldb");
  assert.equal((await aot.selectDebugger("auto", undefined, windows({programs: {gdb: programs.gdb}}))).kind, "gdb");
  for (const gdb of ["C:\\mingw\\bin\\gdb.exe", "C:\\cross\\x86_64-w64-mingw32-gdb.exe"]) {
    assert.equal((await aot.selectDebugger("auto", gdb, windows({cppTools: true}))).kind, "gdb");
  }
  await assert.rejects(aot.selectDebugger("cppvsdbg", undefined, windows()), /ms-vscode\.cpptools.*lldb.*gdb/s);
  await assert.rejects(aot.selectDebugger("auto", undefined, windows({programs: {gdb: programs.gdb}, gdbVersion: "12.1"})),
    /No native debugger found.*ms-vscode\.cpptools.*gdb 14 or newer/s);
});

test("Windows may leave off a program's .exe", () => temporary(root => {
  write(path.join(root, "app.exe"));
  const bare = path.join(root, "app");
  assert.equal(aot.resolveProgram(bare, "win32"), `${bare}.exe`);
  assert.equal(aot.resolveProgram(`${bare}.exe`, "win32"), `${bare}.exe`);
  assert.equal(aot.resolveProgram(bare, "linux"), bare);
  assert.equal(aot.resolveProgram(path.join(root, "none"), "win32"), path.join(root, "none"));
}));

test("Windows merges environment names whatever their case", () => {
  assert.deepEqual(aot.mergeEnvironment("win32", {Path: "a", B: "1"}, {PATH: "b", C: undefined}), {PATH: "b", B: "1"});
  assert.deepEqual(aot.mergeEnvironment("linux", {Path: "a"}, {PATH: "b"}), {Path: "a", PATH: "b"});
});

test("a missing script is named", () => temporary(root => {
  const scripts = aot.debugScriptsIn(root);
  for (const [kind, file] of [["vsdbg", "haxeon.natvis"], ["lldb", "haxeon_lldb.py"], ["gdb", "haxeon_gdb.py"]]) {
    assert.throws(() => aot.requireDebugScript(kind, scripts), error => error.message.includes(path.join(root, file)));
    write(path.join(root, file));
    aot.requireDebugScript(kind, scripts);
  }
}));

/** Runs `fn` with the extension believing it is on Windows; paths stay this system's, which Windows' rules also read. */
async function asWindows(fn) {
  const platform = Object.getOwnPropertyDescriptor(process, "platform");
  const sdk = process.env.HAXEON_SDK;
  Object.defineProperty(process, "platform", {...platform, value: "win32"});
  try {
    await fn();
  } finally {
    Object.defineProperty(process, "platform", platform);
    if (sdk === undefined) delete process.env.HAXEON_SDK;
    else process.env.HAXEON_SDK = sdk;
  }
}

test("a Windows AOT launch starts a cppvsdbg session with the SDK's natvis", () => temporary(root => asWindows(async () => {
  project(root);
  const debug = path.join(root, "sdk", "share", "debug");
  write(path.join(debug, "haxeon_gdb.py"));
  write(path.join(root, "build", "windows-debug", "bin", "app.exe"));
  process.env.HAXEON_SDK = path.join(root, "sdk");
  const {provider, seen} = providers({cppTools: true});
  const launch = extra => provider.resolveDebugConfigurationWithSubstitutedVariables(undefined,
    {type: "haxeon", request: "launch", name: "x", cwd: root, backend: "aot", ...extra});

  assert.equal(await launch({noBuild: true}), undefined);
  assert.match(seen.errors.pop(), /debugger script is missing.*haxeon\.natvis/);
  assert.deepEqual(seen.started, []);

  write(path.join(debug, "haxeon.natvis"));
  for (const extra of [{noBuild: true},
    {program: "build/windows-debug/bin/app", preLaunchTask: "t", sourceFileMap: {"D:\\ci": "C:\\src"}}]) {
    // The session is the C/C++ extension's own, so the "haxeon" one is dropped.
    assert.equal(await launch(extra), undefined);
    assert.deepEqual(seen.errors, []);
    const started = seen.started.pop();
    assert.equal(started.type, "cppvsdbg");
    assert.equal(started.program, path.join(root, "build", "windows-debug", "bin", "app.exe"));
    assert.equal(started.visualizerFile, path.join(debug, "haxeon.natvis"));
    assert.equal(started.preLaunchTask, undefined);
    assert.equal(started.backend, undefined);
    assert.equal(Object.values(started.sourceFileMap)[0], path.join(root, "src"));
    assert.equal(started.sourceFileMap["D:\\ci"], extra.sourceFileMap && "C:\\src");
  }
})));

(async () => {
  for (const {name, fn} of tests) {
    await fn();
    console.log(`PASS: ${name}`);
  }
  console.log(`All ${tests.length} tests passed.`);
})().catch(error => {
  console.error(error);
  process.exit(1);
});
