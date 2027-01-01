// The AOT backend of the "haxeon" debug type (docs/adr/0026, decision 7): the program is built ahead of time with full debug
// information and debugged by the platform's native debugger, with the SDK's scripts loaded so that values print as Haxe
// values. Nothing here imports "vscode", so the tests drive the same code the extension runs.
import {ChildProcess, execFile, spawn} from "node:child_process";
import {existsSync, readdirSync, realpathSync, statSync} from "node:fs";
import {mkdtemp, readFile, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import * as path from "node:path";
import {promisify} from "node:util";
import {ResolvedCli, resolveCli} from "./cli";

/** "cppvsdbg", the C/C++ extension's name for the Visual Studio debugger, is "vsdbg". */
export type NativeDebugger = "auto" | "lldb" | "gdb" | "vsdbg" | "cppvsdbg";

export interface DebuggerChoice {
  kind: "lldb" | "gdb" | "vsdbg";
  /** The executable; none for vsdbg, which the C/C++ extension provides. */
  command?: string;
  gdbMajor?: number;
}

export interface DebuggerProbes {
  platform: NodeJS.Platform;
  /** The program named `name` on PATH, if any. */
  find(name: string): string | undefined;
  /** What `command args` prints, or undefined when it fails. */
  output(command: string, args: string[]): Promise<string | undefined>;
  hasCppTools: boolean;
}

export function pathProbes(env: NodeJS.ProcessEnv, hasCppTools: boolean,
    platform: NodeJS.Platform = process.platform): DebuggerProbes {
  return {
    platform,
    hasCppTools,
    find(name) {
      const resolved = resolveCli(name, [], env, platform);
      return resolved.found ? resolved.command : undefined;
    },
    async output(command, args) {
      try {
        return (await promisify(execFile)(command, args, {env, timeout: 30_000})).stdout.toString();
      } catch {
        return undefined;
      }
    }
  };
}

/** lldb-dap, under the names distributions and older LLVM releases give it. */
async function findLldbDap(probes: DebuggerProbes): Promise<string | undefined> {
  const names = ["lldb-dap"];
  for (let version = 23; version >= 16; version--) names.push(`lldb-dap-${version}`);
  names.push("lldb-vscode");
  for (let version = 17; version >= 14; version--) names.push(`lldb-vscode-${version}`);
  for (const name of names) {
    const found = probes.find(name);
    if (found) return found;
  }
  if (probes.platform !== "darwin") return undefined;
  // Xcode's tools are not on PATH.
  const xcode = (await probes.output("xcrun", ["--find", "lldb-dap"]))?.trim();
  return xcode || undefined;
}

/** The gdb at `command`, if it has the DAP interpreter (gdb 14, with Python); else why it cannot be used. */
async function probeGdb(probes: DebuggerProbes, command: string): Promise<DebuggerChoice | string> {
  const text = await probes.output(command,
    ["-q", "-nx", "-batch", "-ex", "python import gdb.dap", "-ex", "python print('haxeon-gdb ' + gdb.VERSION)"]);
  const major = text === undefined ? undefined : /^haxeon-gdb (\d+)/m.exec(text)?.[1];
  if (major === undefined || Number(major) < 14) {
    return `${command} cannot run as a debug adapter: gdb 14 or newer, built with Python, is required`;
  }
  return {kind: "gdb", command, gdbMajor: Number(major)};
}

/** `platform`'s path rules, whatever system this runs on. */
function pathOf(platform: NodeJS.Platform): path.PlatformPath {
  return platform === "win32" ? path.win32 : path.posix;
}

/** gdb and lldb read a backslash in a command as an escape, and take "/" on Windows. */
function commandPath(file: string, platform: NodeJS.Platform): string {
  return platform === "win32" ? file.replace(/\\/g, "/") : file;
}

const INSTALL_HINT = "Install lldb-dap (LLVM; Ubuntu: apt install lldb) or gdb 14 or newer, put it on PATH, "
  + "or set \"debuggerPath\" in the launch configuration.";

/** The native debugger for a launch configuration; throws with what to do when there is none. */
export async function selectDebugger(requested: NativeDebugger, debuggerPath: string | undefined,
    probes: DebuggerProbes): Promise<DebuggerChoice> {
  const vsdbg = (): DebuggerChoice => {
    if (probes.platform !== "win32") throw new Error("\"nativeDebugger\": \"vsdbg\" is the Visual Studio debugger, which runs on Windows only.");
    if (!probes.hasCppTools) {
      throw new Error("Debugging an AOT build with the Visual Studio debugger needs the C/C++ extension (ms-vscode.cpptools). "
        + "Install it, or set \"nativeDebugger\" to \"lldb\" or \"gdb\".");
    }
    return {kind: "vsdbg"};
  };
  const lldb = async (): Promise<DebuggerChoice | undefined> => {
    const command = debuggerPath ?? await findLldbDap(probes);
    return command ? {kind: "lldb", command} : undefined;
  };
  const gdb = async (): Promise<DebuggerChoice | string | undefined> => {
    const command = debuggerPath ?? probes.find("gdb");
    return command ? probeGdb(probes, command) : undefined;
  };

  switch (requested) {
    case "vsdbg":
    case "cppvsdbg":
      return vsdbg();
    case "lldb": {
      const found = await lldb();
      if (!found) throw new Error(`No lldb-dap found on PATH. ${INSTALL_HINT}`);
      return found;
    }
    case "gdb": {
      const found = await gdb();
      if (found === undefined) throw new Error(`No gdb found on PATH. ${INSTALL_HINT}`);
      if (typeof found === "string") throw new Error(`${found}. ${INSTALL_HINT}`);
      return found;
    }
    case "auto": {
      // The Windows build's PDB is the Visual Studio debugger's; gdb reads no PDB.
      if (probes.platform === "win32" && probes.hasCppTools && !debuggerPath) return vsdbg();
      if (debuggerPath) {
        // "gdb", "gdb.exe", "gdb-16" or a cross build's "x86_64-w64-mingw32-gdb.exe".
        const isGdb = /(^|-)gdb([-.]|$)/i.test(pathOf(probes.platform).basename(debuggerPath));
        return selectDebugger(isGdb ? "gdb" : "lldb", debuggerPath, probes);
      }
      const found = await lldb();
      if (found) return found;
      const fallback = await gdb();
      if (typeof fallback === "object") return fallback;
      if (probes.platform === "win32") {
        throw new Error("No native debugger found. Install the C/C++ extension (ms-vscode.cpptools), or put LLVM's lldb-dap "
          + `or gdb 14 or newer on PATH${fallback ? ` (${fallback})` : ""}.`);
      }
      throw new Error(`No native debugger found on PATH${fallback ? ` (${fallback})` : ""}. ${INSTALL_HINT}`);
    }
    default:
      throw new Error(`Unknown "nativeDebugger" "${requested}": use "auto", "lldb", "gdb", "vsdbg" or "cppvsdbg".`);
  }
}

export interface DebugScripts {
  gdb: string;
  lldb: string;
  natvis: string;
}

export function debugScriptsIn(directory: string, platform?: NodeJS.Platform): DebugScripts {
  const {join} = platform ? pathOf(platform) : path;
  return {
    gdb: join(directory, "haxeon_gdb.py"),
    lldb: join(directory, "haxeon_lldb.py"),
    natvis: join(directory, "haxeon.natvis")
  };
}

/** Throws unless the SDK has the script the chosen debugger prints Haxe values with. */
export function requireDebugScript(kind: DebuggerChoice["kind"], scripts: DebugScripts): void {
  const script = kind === "vsdbg" ? scripts.natvis : scripts[kind];
  if (!existsSync(script)) {
    throw new Error(`The SDK's debugger script is missing: ${script}. Rebuild or reinstall the Haxeon SDK, `
      + "or set HAXEON_SDK to one that has share/debug.");
  }
}

/**
 * The SDK's `share/debug` when no build said where it is: `HAXEON_SDK`'s, the one of the SDK the haxeon command belongs to
 * (`<sdk>/bin/haxeon`, or a checkout's `scripts/haxeon`), else a workspace's `out/sdk`.
 */
export function findDebugScriptsDirectory(haxeon: string | undefined, workspaceFolders: readonly string[],
    env: NodeJS.ProcessEnv = process.env): string | undefined {
  const candidates: string[] = [];
  if (env.HAXEON_SDK) candidates.push(env.HAXEON_SDK);
  if (haxeon) {
    let real = haxeon;
    try { real = realpathSync(haxeon); } catch { /* not a file: nothing to follow */ }
    const parent = path.dirname(path.dirname(real));
    candidates.push(parent, path.join(parent, "out", "sdk"));
  }
  for (const folder of workspaceFolders) candidates.push(path.join(folder, "out", "sdk"));
  return candidates.map(sdk => path.join(sdk, "share", "debug"))
    .find(directory => existsSync(path.join(directory, "haxeon_gdb.py")));
}

/** What `haxeon run --aot --launch-plan` writes that a debugger needs. */
export interface AotPlan {
  command: string;
  environment?: Record<string, string>;
  debugScripts: string;
  stdlib?: string;
  classPaths: string[];
}

/** Builds the project in `cwd` ahead of time for a debugger, and reports the build's output through `output`. */
export async function buildAot(haxeon: ResolvedCli, cwd: string, env: NodeJS.ProcessEnv,
    output: (text: string) => void, signal?: AbortSignal): Promise<AotPlan> {
  const scratch = await mkdtemp(path.join(tmpdir(), "haxeon-aot-"));
  try {
    const planFile = path.join(scratch, "launch.json");
    const args = ["run", "--aot", "--color=never", "--launch-plan", planFile];
    const child = haxeon.needsShell
      ? spawn(process.env.ComSpec ?? "cmd.exe", ["/d", "/c", haxeon.command, ...args], {cwd, env, signal})
      : spawn(haxeon.command, args, {cwd, env, signal});
    child.stdout?.on("data", chunk => output(chunk.toString()));
    child.stderr?.on("data", chunk => output(chunk.toString()));
    const status = await new Promise<number | string>((resolve, reject) => {
      child.on("error", reject);
      child.on("close", (code, killed) => resolve(code ?? killed ?? "unknown"));
    });
    if (status !== 0) throw new Error(`The AOT build failed (status ${status}).`);
    const plan = JSON.parse(await readFile(planFile, "utf8")) as AotPlan;
    if (!plan.debugScripts) throw new Error("This haxeon does not build AOT programs for a debugger; update it.");
    return plan;
  } finally {
    await rm(scratch, {recursive: true, force: true});
  }
}

/** The executable an earlier `haxeon build --aot` of the project in `cwd` left, for `noBuild`. */
export function builtExecutable(cwd: string, platform: NodeJS.Platform = process.platform): string {
  const os = platform === "win32" ? "windows" : platform === "darwin" ? "macos" : "linux";
  const directory = path.join(cwd, "build", `${os}-debug`, "bin");
  let found: string[] = [];
  try {
    found = readdirSync(directory).filter(name => {
      if (platform === "win32") return name.toLowerCase().endsWith(".exe");
      const file = statSync(path.join(directory, name));
      return !name.includes(".") && file.isFile() && (file.mode & 0o111) !== 0;
    });
  } catch { /* not built */ }
  if (found.length !== 1) {
    throw new Error(`"noBuild" found no single executable in ${directory}. Run "haxeon build --aot" or set "program".`);
  }
  return path.join(directory, found[0]);
}

/** The program a launch configuration names: on Windows its ".exe" may be left off. */
export function resolveProgram(program: string, platform: NodeJS.Platform = process.platform): string {
  const isFile = (file: string) => statSync(file, {throwIfNoEntry: false})?.isFile() === true;
  return platform === "win32" && !isFile(program) && isFile(`${program}.exe`) ? `${program}.exe` : program;
}

/** The environments over one another, the later winning. Windows reads "Path" and "PATH" as one variable. */
export function mergeEnvironment(platform: NodeJS.Platform,
    ...sources: Array<Record<string, unknown> | undefined>): Record<string, string> {
  const merged = new Map<string, [string, string]>();
  for (const source of sources) {
    for (const [name, value] of Object.entries(source ?? {})) {
      if (value !== undefined) merged.set(platform === "win32" ? name.toUpperCase() : name, [name, String(value)]);
    }
  }
  return Object.fromEntries(merged.values());
}

export interface AotTarget {
  /** Whose path rules `program` and the rest follow; this system's by default. */
  platform?: NodeJS.Platform;
  name: string;
  program: string;
  cwd: string;
  args: string[];
  env: Record<string, string>;
  stopOnEntry: boolean;
  scripts: DebugScripts;
  /** Where the program's sources are: its `#line` directives name them relative to these. */
  sourceRoots: string[];
  initCommands: string[];
}

/** The directory the C compiler ran in, which its line tables put before a source's name. */
function buildTree(target: AotTarget): string {
  const {dirname} = pathOf(target.platform ?? process.platform);
  return dirname(dirname(target.program));
}

/** The command line of `gdb` as a debug adapter. */
export function gdbArguments(target: AotTarget): string[] {
  const platform = target.platform ?? process.platform;
  const args = ["-q", "-i=dap", "-iex", `source ${commandPath(target.scripts.gdb, platform)}`];
  // Each `directory` goes before the ones before it.
  for (const root of [...target.sourceRoots].reverse()) {
    args.push("-iex", `directory "${commandPath(root, platform)}"`);
  }
  for (const command of target.initCommands) args.push("-iex", command);
  return args;
}

/** The launch request's arguments for lldb-dap or gdb. */
export function adapterLaunchArguments(kind: "lldb" | "gdb", target: AotTarget, gdbMajor = 0): Record<string, unknown> {
  const platform = target.platform ?? process.platform;
  const common = {program: target.program, cwd: target.cwd, args: target.args};
  if (kind === "gdb") {
    // gdb's launch puts the program and the directory into its "file" and "cd" commands.
    const file = commandPath(target.program, platform);
    // gdb before 16 puts the program, unquoted, in its "file" command, which splits it at a space.
    const program = gdbMajor < 16 && /[\s"']/.test(file) ? `"${file.replace(/["\\]/g, "\\$&")}"` : file;
    return {...common, program, cwd: commandPath(target.cwd, platform), env: target.env, stopAtBeginningOfMainSubprogram: target.stopOnEntry};
  }
  return {
    ...common,
    env: Object.entries(target.env).map(([key, value]) => `${key}=${value}`),
    stopOnEntry: target.stopOnEntry,
    initCommands: [
      `command script import "${commandPath(target.scripts.lldb, platform)}"`,
      ...target.sourceRoots.map(root =>
        `settings append target.source-map "${commandPath(buildTree(target), platform)}" "${commandPath(root, platform)}"`),
      ...target.initCommands
    ]
  };
}

/** The `cppvsdbg` configuration the Visual Studio debugger is started with. */
export function vsdbgConfiguration(target: AotTarget) {
  return {
    type: "cppvsdbg",
    request: "launch",
    name: target.name,
    program: target.program,
    args: target.args,
    cwd: target.cwd,
    environment: Object.entries(target.env).map(([name, value]) => ({name, value})),
    stopAtEntry: target.stopOnEntry,
    visualizerFile: target.scripts.natvis,
    // One prefix maps to one directory: the project's own sources.
    ...(target.sourceRoots.length > 0 ? {sourceFileMap: {[buildTree(target)]: target.sourceRoots[0]}} : {})
  };
}

interface DapMessage {
  type?: string;
  command?: string;
  [key: string]: unknown;
}

/**
 * gdb before 16 starts the program as soon as it is asked to launch, which a client does before it sends its breakpoints.
 * This holds the launch request until the client says it is configured.
 */
export class DeferredLaunch {
  private launch: DapMessage | undefined;
  private configured = false;

  /** What to send to the adapter, in order, for a message of the client's. */
  push(message: DapMessage): DapMessage[] {
    if (message.type !== "request") return [message];
    if (message.command === "launch" && !this.configured) {
      this.launch = message;
      return [];
    }
    if (message.command === "configurationDone") {
      this.configured = true;
      const held = this.launch;
      this.launch = undefined;
      return held ? [message, held] : [message];
    }
    return [message];
  }
}

/** A gdb debug adapter behind `DeferredLaunch`: DAP messages in through `send`, out through `receive`. */
export class GdbAdapter {
  private readonly child: ChildProcess;
  private readonly order = new DeferredLaunch();
  private readonly defer: boolean;
  private buffer = Buffer.alloc(0);

  constructor(command: string, args: string[], receive: (message: DapMessage) => void,
      closed: (reason: string) => void, log: (text: string) => void = () => {}, defer = true) {
    this.defer = defer;
    this.child = spawn(command, args, {stdio: ["pipe", "pipe", "pipe"]});
    this.child.on("error", error => closed(error.message));
    this.child.on("exit", (code, signal) => closed(`gdb exited (${code ?? signal})`));
    this.child.stdin?.on("error", () => { /* reported by "exit" */ });
    this.child.stderr?.on("data", chunk => log(chunk.toString()));
    this.child.stdout?.on("data", (chunk: Buffer) => {
      this.buffer = Buffer.concat([this.buffer, chunk]);
      let separator: number;
      while ((separator = this.buffer.indexOf("\r\n\r\n")) >= 0) {
        const size = Number(/Content-Length: (\d+)/i.exec(this.buffer.subarray(0, separator).toString())?.[1]);
        const end = separator + 4 + size;
        if (!(this.buffer.length >= end)) break;
        const body = this.buffer.subarray(separator + 4, end).toString();
        this.buffer = this.buffer.subarray(end);
        receive(JSON.parse(body) as DapMessage);
      }
    });
  }

  send(message: DapMessage): void {
    for (const next of this.defer ? this.order.push(message) : [message]) {
      const body = JSON.stringify(next);
      this.child.stdin?.write(`Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
    }
  }

  dispose(): void {
    this.child.stdin?.end();
    this.child.kill();
  }
}
