import {stat} from "node:fs/promises";
import {join, resolve} from "node:path";
import * as vscode from "vscode";
import {
  AotTarget,
  DebuggerChoice,
  GdbAdapter,
  adapterLaunchArguments,
  buildAot,
  builtExecutable,
  debugScriptsIn,
  findDebugScriptsDirectory,
  gdbArguments,
  mergeEnvironment,
  pathProbes,
  requireDebugScript,
  resolveProgram,
  selectDebugger,
  vsdbgConfiguration
} from "./aotDebug";
import {ResolvedCli, resolveCli} from "./cli";
import {findNearestProjectDir} from "./testExplorer";

const type = "haxeon";
const launch = {type, name: "Launch Haxeon", request: "launch"};

async function isFile(filePath: string): Promise<boolean> {
  return stat(filePath).then(file => file.isFile(), () => false);
}

async function hasProject(directory: string): Promise<boolean> {
  return (await isFile(join(directory, "haxeon.toml"))) || (await isFile(join(directory, "haxeon.json")));
}

function haxeonCli(folder: vscode.WorkspaceFolder | undefined): {configured: string; resolved: ResolvedCli; folders: string[]} {
  const configured = vscode.workspace.getConfiguration("haxeon", folder?.uri).get<string>("server.path", "haxeon");
  const folders = (folder ? [folder] : vscode.workspace.workspaceFolders ?? []).map(entry => entry.uri.fsPath);
  return {configured, resolved: resolveCli(configured, folders), folders};
}

/** gdb behind the adapter that orders its launch (`GdbAdapter`), as VS Code's inline adapter. */
class InlineGdbAdapter implements vscode.DebugAdapter {
  private readonly messages = new vscode.EventEmitter<vscode.DebugProtocolMessage>();
  readonly onDidSendMessage = this.messages.event;
  private readonly gdb: GdbAdapter;
  private disposed = false;

  constructor(command: string, args: string[]) {
    this.gdb = new GdbAdapter(command, args, message => this.messages.fire(message), reason => {
      if (this.disposed) return;
      this.messages.fire({type: "event", event: "output", seq: 0, body: {category: "stderr", output: `${reason}\n`}} as vscode.DebugProtocolMessage);
      this.messages.fire({type: "event", event: "terminated", seq: 0} as vscode.DebugProtocolMessage);
    });
  }

  handleMessage(message: vscode.DebugProtocolMessage): void {
    this.gdb.send(message as {type?: string});
  }

  dispose(): void {
    this.disposed = true;
    this.gdb.dispose();
    this.messages.dispose();
  }
}

/** What the adapter factory reads of a resolved AOT configuration. */
interface AotAdapter {
  choice: DebuggerChoice;
  args: string[];
}

/**
 * Builds an AOT launch configuration's program and completes the configuration for the native debugger's adapter. The Visual
 * Studio debugger is the C/C++ extension's own debug type, so it is started as a session of its own.
 */
async function resolveAot(folder: vscode.WorkspaceFolder | undefined, configuration: vscode.DebugConfiguration,
    output: () => vscode.OutputChannel): Promise<vscode.DebugConfiguration | undefined> {
  if (configuration.request !== "launch") throw new Error("The \"aot\" backend launches programs; it does not attach.");
  const cwd: string = configuration.cwd;
  // Before the build, which is long to wait through only to learn that there is no debugger.
  const choice = await selectDebugger(configuration.nativeDebugger ?? "auto", configuration.debuggerPath,
    pathProbes(process.env, vscode.extensions.getExtension("ms-vscode.cpptools") !== undefined));
  const cli = haxeonCli(folder);
  let program: string | undefined = configuration.program ? resolve(cwd, configuration.program) : undefined;
  let scripts: string | undefined;
  let sourceRoots: string[] | undefined = configuration.sourceRoots?.map((root: string) => resolve(cwd, root));
  let planEnvironment: Record<string, string> = {};
  if (!program && !configuration.noBuild) {
    if (!cli.resolved.found) {
      throw new Error(`Could not find Haxeon executable "${cli.configured}". Install Haxeon or set "haxeon.server.path".`);
    }
    const channel = output();
    channel.clear();
    const plan = await vscode.window.withProgress(
      {location: vscode.ProgressLocation.Notification, title: "Building the AOT program", cancellable: true},
      (_progress, token) => {
        const abort = new AbortController();
        token.onCancellationRequested(() => abort.abort());
        return buildAot(cli.resolved, cwd, process.env, text => channel.append(text), abort.signal);
      }
    ).then(value => value, error => {
      if (error?.name === "AbortError") return undefined;
      channel.show(true);
      throw error;
    });
    if (!plan) return undefined;
    program = plan.command;
    scripts = plan.debugScripts;
    planEnvironment = plan.environment ?? {};
    sourceRoots ??= [...plan.classPaths, ...(plan.stdlib ? [plan.stdlib] : [])];
  }
  program = program ? resolveProgram(program) : builtExecutable(cwd);
  if (!await isFile(program)) throw new Error(`The program to debug is missing: ${program}`);
  scripts ??= findDebugScriptsDirectory(cli.resolved.found ? cli.resolved.command : undefined, cli.folders);
  if (!scripts) {
    throw new Error("Could not find the SDK's debugger scripts (share/debug). Set \"haxeon.server.path\" to an installed haxeon, "
      + "or HAXEON_SDK to its SDK.");
  }
  const debugScripts = debugScriptsIn(scripts);
  requireDebugScript(choice.kind, debugScripts);
  sourceRoots ??= [resolve(cwd, "src")];
  const environment = mergeEnvironment(process.platform, process.env, planEnvironment, configuration.env);
  const target: AotTarget = {
    name: configuration.name,
    program,
    cwd,
    args: configuration.args ?? [],
    env: environment,
    stopOnEntry: configuration.stopOnEntry === true,
    scripts: debugScripts,
    sourceRoots,
    initCommands: configuration.initCommands ?? []
  };
  if (choice.kind === "vsdbg") {
    const {preLaunchTask, type: _type, backend: _backend, ...rest} = configuration;
    const vsdbg = vsdbgConfiguration(target);
    // The configuration's own "sourceFileMap" adds to the build's, and wins over it.
    const sourceFileMap = {...vsdbg.sourceFileMap, ...configuration.sourceFileMap};
    await vscode.debug.startDebugging(folder, {...rest, ...vsdbg, sourceFileMap});
    return undefined;
  }
  const adapter: AotAdapter = {choice, args: choice.kind === "gdb" ? gdbArguments(target) : []};
  return {...configuration, ...adapterLaunchArguments(choice.kind, target, choice.gdbMajor), haxeonAdapter: adapter};
}

export function registerDebugger(context: vscode.ExtensionContext): void {
  let buildOutput: vscode.OutputChannel | undefined;
  const output = () => {
    if (!buildOutput) context.subscriptions.push(buildOutput = vscode.window.createOutputChannel("Haxeon AOT Build"));
    return buildOutput;
  };

  const provideDebugConfigurations = async (folder: vscode.WorkspaceFolder | undefined) =>
    folder && await hasProject(folder.uri.fsPath) ? [{...launch}] : [];

  context.subscriptions.push(
    vscode.debug.registerDebugConfigurationProvider(type, {
      provideDebugConfigurations,
      async resolveDebugConfiguration(folder, configuration) {
        if (configuration.type) return configuration;
        const document = vscode.window.activeTextEditor?.document;
        const workspaceFolder = folder ?? (document && vscode.workspace.getWorkspaceFolder(document.uri)) ??
          vscode.workspace.workspaceFolders?.[0];
        if (document?.uri.scheme === "file") {
          const nearest = findNearestProjectDir(document.uri.fsPath, workspaceFolder?.uri.fsPath);
          if (nearest) return {...configuration, ...launch, cwd: nearest};
        }
        if (workspaceFolder && await hasProject(workspaceFolder.uri.fsPath)) {
          return {...configuration, ...launch, cwd: workspaceFolder.uri.fsPath};
        }
        return undefined;
      },
      async resolveDebugConfigurationWithSubstitutedVariables(folder, configuration) {
        configuration.cwd ??= folder?.uri.fsPath;
        const aot = configuration.backend === "aot";
        // A program built already needs no project to build it from.
        const needsProject = configuration.request === "launch" && !(aot && configuration.program);
        if (!configuration.cwd || (needsProject && !await hasProject(configuration.cwd))) {
          void vscode.window.showErrorMessage("Open a project folder containing haxeon.toml or haxeon.json, or set the debug configuration's cwd.");
          return undefined;
        }
        if (aot) {
          try {
            return await resolveAot(folder, configuration, output);
          } catch (error) {
            void vscode.window.showErrorMessage(error instanceof Error ? error.message : String(error));
            return undefined;
          }
        }
        if (configuration.backend !== undefined && configuration.backend !== "hl") {
          void vscode.window.showErrorMessage(`Unknown debug backend "${configuration.backend}": use "hl" or "aot".`);
          return undefined;
        }
        if (process.arch !== "x64" || !["linux", "darwin", "win32"].includes(process.platform)) {
          void vscode.window.showErrorMessage("The Haxeon debugger requires x64 Linux, macOS, or Windows.");
          return undefined;
        }
        return configuration;
      }
    }),
    vscode.debug.registerDebugConfigurationProvider(type, {provideDebugConfigurations}, vscode.DebugConfigurationProviderTriggerKind.Dynamic),
    vscode.debug.registerDebugAdapterDescriptorFactory(type, {
      createDebugAdapterDescriptor(session) {
        const adapter: AotAdapter | undefined = session.configuration.backend === "aot"
          ? session.configuration.haxeonAdapter : undefined;
        if (adapter?.choice.command) {
          const {command, gdbMajor} = adapter.choice;
          return adapter.choice.kind === "gdb" && (gdbMajor ?? 0) < 16
            ? new vscode.DebugAdapterInlineImplementation(new InlineGdbAdapter(command, adapter.args))
            : new vscode.DebugAdapterExecutable(command, adapter.args);
        }
        const configured = vscode.workspace.getConfiguration("haxeon", session.workspaceFolder?.uri).get<string>("server.path", "haxeon");
        const folders = session.workspaceFolder ? [session.workspaceFolder] : vscode.workspace.workspaceFolders ?? [];
        const haxeon = resolveCli(configured, folders.map(folder => folder.uri.fsPath));
        if (!haxeon.found) {
          throw new Error(`Could not find Haxeon executable "${configured}". Install Haxeon or set "haxeon.server.path".`);
        }
        return haxeon.needsShell
          ? new vscode.DebugAdapterExecutable(process.env.ComSpec ?? "cmd.exe", ["/d", "/c", haxeon.command, "debug-adapter"])
          : new vscode.DebugAdapterExecutable(haxeon.command, ["debug-adapter"]);
      }
    })
  );
}
