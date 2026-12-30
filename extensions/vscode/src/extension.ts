import * as vscode from "vscode";
import {
  CloseAction,
  ErrorAction,
  ErrorHandler,
  LanguageClient,
  LanguageClientOptions,
  ServerOptions,
  State
} from "vscode-languageclient/node";
import {ResolvedCli, resolveCli, resolveSymlinkTarget} from "./cli";
import {
  LspLifecycleState,
  SLOW_START_WARNING_MS,
  StatusBarSnapshot,
  WATCHED_FILE_PATTERNS,
  createWatchedFileDeduplicator,
  detectWorkspaceManifests,
  formatServerMessage,
  isTimeoutMessage,
  recordStatusWarning,
  renderStatusBar,
  resolveServerCwd
} from "./lspStatus";
import {ProfilerPanel} from "./profilerPanel";
import {registerDebugger} from "./debug";
import {registerTestExplorer} from "./testExplorer";

let client: LanguageClient | undefined;
let outputChannel: vscode.OutputChannel | undefined;
let statusBarItem: vscode.StatusBarItem | undefined;
let activeWatchers: vscode.FileSystemWatcher[] = [];
let slowStartTimer: NodeJS.Timeout | undefined;
let startupStartedAt: number | undefined;
let restarting: Promise<void> = Promise.resolve();
let statusSnapshot: StatusBarSnapshot = {
  state: "stopped",
  workspaceFolders: [],
  manifests: [],
  warnings: []
};
let activeSlowStartWarning: string | undefined;

interface HaxeonTaskDefinition extends vscode.TaskDefinition {
  command: string;
  args?: string[];
}

const DEFAULT_TASKS: ReadonlyArray<{
  label: string;
  command: string;
  args?: string[];
  group?: vscode.TaskGroup;
}> = [
  {label: "build", command: "build", group: vscode.TaskGroup.Build},
  {label: "check", command: "check", group: vscode.TaskGroup.Build},
  {label: "test", command: "test", group: vscode.TaskGroup.Test},
  {label: "lint", command: "lint"},
  {label: "lint --all", command: "lint", args: ["--all"]},
  {label: "fmt --check", command: "fmt", args: ["--check"]}
];

function refreshWorkspaceContext(): {folders: string[]; manifests: string[]; configuration: string} {
  const folders = getWorkspaceFolderPaths();
  const manifests = detectWorkspaceManifests(folders);
  const configuration = vscode.workspace.getConfiguration("haxeon").get<string>("configuration", "");
  statusSnapshot = {
    ...statusSnapshot,
    workspaceFolders: folders,
    manifests,
    configuration: configuration || undefined
  };
  return {folders, manifests, configuration};
}

function applyStatusBar(): void {
  if (!statusBarItem) return;
  const view = renderStatusBar(statusSnapshot);
  statusBarItem.text = view.text;
  statusBarItem.tooltip = view.tooltip;
}

function updateStatusBar(state: LspLifecycleState, detail?: string): void {
  statusSnapshot = {
    ...statusSnapshot,
    state,
    detail
  };
  applyStatusBar();
}

function addStatusWarning(message: string): void {
  statusSnapshot = {
    ...statusSnapshot,
    warnings: recordStatusWarning(statusSnapshot.warnings, message)
  };
  applyStatusBar();
}

function clearSlowStartTimer(): void {
  if (slowStartTimer) {
    clearTimeout(slowStartTimer);
    slowStartTimer = undefined;
  }
}

function clearSlowStartWarning(): void {
  if (!activeSlowStartWarning) return;
  const target = activeSlowStartWarning;
  activeSlowStartWarning = undefined;
  const filtered = statusSnapshot.warnings.filter(entry => entry !== target);
  if (filtered.length !== statusSnapshot.warnings.length) {
    statusSnapshot = {...statusSnapshot, warnings: filtered};
    applyStatusBar();
  }
}

function disposeWatchers(): void {
  for (const watcher of activeWatchers.splice(0)) {
    watcher.dispose();
  }
}

function logLine(message: string): void {
  outputChannel?.appendLine(message);
}

function offerErrorActions(message: string, settingsKey: string): void {
  // Not awaited: activation and the restart queue must not wait for the user to dismiss the notification.
  void vscode.window.showErrorMessage(message, "Open Settings", "Show Log", "Retry")
    .then(action => {
      if (action === "Open Settings") void vscode.commands.executeCommand("workbench.action.openSettings", settingsKey);
      else if (action === "Show Log") outputChannel?.show(true);
      else if (action === "Retry") void restartServer("user retry");
    });
}

function getWorkspaceFolderPaths(folder?: vscode.WorkspaceFolder): string[] {
  if (folder) return [folder.uri.fsPath];
  return (vscode.workspace.workspaceFolders ?? []).map(entry => entry.uri.fsPath);
}

function createTask(
  definition: HaxeonTaskDefinition,
  scope: vscode.WorkspaceFolder | vscode.TaskScope,
  label: string,
  group?: vscode.TaskGroup
): vscode.Task {
  const folder = typeof scope === "object" ? scope : undefined;
  const configured = vscode.workspace.getConfiguration("haxeon", folder?.uri).get<string>("server.path", "haxeon");
  const resolved = resolveCli(configured, getWorkspaceFolderPaths(folder));
  const args = [definition.command, ...(definition.args ?? [])];
  const execution = new vscode.ShellExecution(resolved.command, args, folder ? {cwd: folder.uri.fsPath} : undefined);
  const task = new vscode.Task(definition, scope, label, "haxeon", execution, "$haxeon");
  if (group) task.group = group;
  return task;
}

function registerTaskProvider(context: vscode.ExtensionContext): void {
  const provider: vscode.TaskProvider = {
    provideTasks(): vscode.Task[] {
      const folders = vscode.workspace.workspaceFolders;
      if (!folders || folders.length === 0) return [];
      const tasks: vscode.Task[] = [];
      for (const folder of folders) {
        for (const spec of DEFAULT_TASKS) {
          const definition: HaxeonTaskDefinition = {
            type: "haxeon",
            command: spec.command,
            ...(spec.args ? {args: spec.args} : {})
          };
          tasks.push(createTask(definition, folder, spec.label, spec.group));
        }
      }
      return tasks;
    },
    resolveTask(task: vscode.Task): vscode.Task | undefined {
      const definition = task.definition as Partial<HaxeonTaskDefinition>;
      if (definition.type !== "haxeon" || typeof definition.command !== "string" || !definition.command) {
        return undefined;
      }
      const scope = task.scope ?? vscode.TaskScope.Workspace;
      return createTask(
        {type: "haxeon", command: definition.command, args: definition.args},
        scope,
        task.name,
        task.group
      );
    }
  };
  context.subscriptions.push(vscode.tasks.registerTaskProvider("haxeon", provider));
}

function sendActiveConfiguration(target: LanguageClient): void {
  const {configuration} = refreshWorkspaceContext();
  logLine(`Sending active configuration: ${configuration || "(default)"}`);
  applyStatusBar();
  void target.sendNotification("workspace/didChangeConfiguration", {
    settings: {haxeon: {configuration}}
  });
}

function createClient(
  resolved: ResolvedCli,
  args: string[],
  workspaceFolders: readonly string[]
): LanguageClient {
  const command =
    resolved.needsShell && /\s/.test(resolved.command) && !/^".*"$/.test(resolved.command)
      ? `"${resolved.command}"`
      : resolved.command;
  const cwd = resolveServerCwd(workspaceFolders);
  const serverOptions: ServerOptions = {
    command,
    args,
    options: resolved.needsShell || cwd
      ? {...(resolved.needsShell ? {shell: true} : {}), ...(cwd ? {cwd} : {})}
      : undefined
  };

  disposeWatchers();
  const watchers = WATCHED_FILE_PATTERNS.map(pattern => vscode.workspace.createFileSystemWatcher(pattern));
  activeWatchers = watchers;
  const shouldForwardFileEvent = createWatchedFileDeduplicator();
  let defaultErrorHandler: ErrorHandler | undefined;
  let instance: LanguageClient | undefined;

  const clientOptions: LanguageClientOptions = {
    documentSelector: [
      {scheme: "file", language: "haxeon"},
      {scheme: "untitled", language: "haxeon"},
      {scheme: "file", language: "hxon"},
      {scheme: "untitled", language: "hxon"}
    ],
    synchronize: {
      fileEvents: watchers
    },
    middleware: {
      workspace: {
        didChangeWatchedFile(event, next) {
          if (!shouldForwardFileEvent(event.uri, event.type)) {
            return Promise.resolve();
          }
          return next(event);
        }
      }
    },
    errorHandler: {
      error(error, message, count) {
        const detail = error instanceof Error ? error.message : String(error);
        logLine(`[client error] Transport error (#${count ?? 1}): ${detail}`);
        addStatusWarning(`Transport error: ${detail}`);
        if (instance && client === instance) {
          updateStatusBar("error", detail);
        }
        return defaultErrorHandler
          ? defaultErrorHandler.error(error, message, count)
          : {action: ErrorAction.Continue};
      },
      async closed() {
        clearSlowStartTimer();
        const decision = defaultErrorHandler
          ? await defaultErrorHandler.closed()
          : {action: CloseAction.DoNotRestart};
        if (decision.action === CloseAction.Restart) {
          logLine("[client] Language server connection closed unexpectedly; restarting.");
          if (instance && client === instance) {
            updateStatusBar("restarting", "Connection closed; restarting");
          }
        } else {
          logLine("[client] Language server connection closed; automatic restart disabled after repeated failures.");
          if (instance && client === instance) {
            addStatusWarning("Server closed unexpectedly and stopped restarting.");
            updateStatusBar("error", "Connection closed (click to restart)");
          }
        }
        return decision;
      }
    },
    outputChannel
  };

  instance = new LanguageClient("haxeon", "Haxeon Language Server", serverOptions, clientOptions);
  defaultErrorHandler = instance.createDefaultErrorHandler();
  return instance;
}

async function stopClient(preserveRestartingState = false): Promise<void> {
  clearSlowStartTimer();
  const current = client;
  client = undefined;
  if (!current) {
    disposeWatchers();
    return;
  }
  ProfilerPanel.closeCurrent();
  try {
    await current.stop();
  } catch {
    // The server may never have started; there is nothing left to stop.
  } finally {
    disposeWatchers();
  }
  if (!preserveRestartingState) {
    updateStatusBar("stopped");
  }
}

async function startClient(reason: string): Promise<void> {
  const isRestart = client !== undefined || reason !== "startup";
  clearSlowStartTimer();
  activeSlowStartWarning = undefined;
  if (isRestart) {
    logLine(`Restarting Haxeon language server (${reason})...`);
    updateStatusBar("restarting", reason);
  }
  await stopClient(isRestart);

  const {folders, manifests, configuration} = refreshWorkspaceContext();
  const config = vscode.workspace.getConfiguration("haxeon");
  const configuredPath = config.get<string>("server.path", "haxeon");
  const args = config.get<string[]>("server.args", ["lsp"]);
  const resolved = resolveCli(configuredPath, folders);
  const serverRealPath = resolved.found ? resolveSymlinkTarget(resolved.command) : undefined;
  const cwd = resolveServerCwd(folders);

  statusSnapshot = {
    ...statusSnapshot,
    serverPath: resolved.found ? resolved.command : configuredPath,
    serverRealPath,
    serverArgs: args,
    warnings: []
  };

  if (!resolved.found) {
    const detail = `Could not find Haxeon executable "${configuredPath}".`;
    logLine(detail);
    if (resolved.nonExecutable && resolved.nonExecutable.length > 0) {
      logLine("Found matching file(s) without execute permission (run chmod +x):");
      for (const candidate of resolved.nonExecutable) {
        logLine(`  - ${candidate}`);
      }
    }
    if (resolved.searched.length > 0) {
      logLine("Searched locations:");
      for (const candidate of resolved.searched) {
        logLine(`  - ${candidate}`);
      }
    }
    logLine("Install Haxeon or configure \"haxeon.server.path\" in VS Code settings.");
    updateStatusBar("error", detail);
    const hint = resolved.nonExecutable && resolved.nonExecutable.length > 0
      ? ` Found non-executable file at ${resolved.nonExecutable[0]} (missing execute permission).`
      : "";
    offerErrorActions(
      `${detail}${hint} Install Haxeon or configure "haxeon.server.path" in Settings.`,
      "haxeon.server.path"
    );
    return;
  }

  logLine(
    `${isRestart ? "Restarting" : "Starting"} Haxeon language server`
    + ` (${reason}): ${resolved.command}`
    + `${serverRealPath ? ` -> ${serverRealPath}` : ""}`
    + ` ${args.join(" ")}`
  );
  logLine(`  cwd: ${cwd ?? "(default)"}`);
  logLine(`  workspaces: ${folders.length > 0 ? folders.join(", ") : "(none)"}`);
  logLine(
    `  manifests: ${manifests.length > 0 ? manifests.join(", ") : "(none at workspace root; server searches subdirectories)"}`
  );
  if (configuration) {
    logLine(`  configuration: ${configuration}`);
  }
  logLine(`  watchers: ${WATCHED_FILE_PATTERNS.join(", ")}`);

  startupStartedAt = Date.now();
  updateStatusBar(isRestart ? "restarting" : "starting");

  const next = createClient(resolved, args, folders);
  client = next;

  slowStartTimer = setTimeout(() => {
    if (client !== next) return;
    const elapsedSec = Math.round((Date.now() - (startupStartedAt ?? Date.now())) / 1000);
    const warning = `Initialization is still running after ${elapsedSec}s (workspace: ${folders[0] ?? "(none)"}; manifests: ${manifests.length > 0 ? manifests.join(", ") : "none at root"}).`;
    activeSlowStartWarning = warning;
    logLine(`[client warn] ${warning}`);
    logLine("  Tip: On large monorepos the initial workspace scan may still be running. Check haxeon.configuration or server logs below.");
    addStatusWarning(warning);
    updateStatusBar(statusSnapshot.state === "restarting" ? "restarting" : "starting", warning);
  }, SLOW_START_WARNING_MS);

  next.onNotification("window/showMessage", (params: {type?: number; message?: string}) => {
    const raw = typeof params?.message === "string" ? params.message : String(params?.message ?? "");
    const formatted = formatServerMessage("showMessage", params?.type, raw);
    logLine(formatted.logLine);
    if (client === next && formatted.recordAsWarning) {
      addStatusWarning(raw);
    }
    if (formatted.severity === "error") void vscode.window.showErrorMessage(raw);
    else if (formatted.severity === "warn") void vscode.window.showWarningMessage(raw);
    else if (formatted.severity === "info") void vscode.window.showInformationMessage(raw);
  });

  next.onNotification("window/logMessage", (params: {type?: number; message?: string}) => {
    const raw = typeof params?.message === "string" ? params.message : String(params?.message ?? "");
    const formatted = formatServerMessage("logMessage", params?.type, raw);
    logLine(formatted.logLine);
    if (client === next && formatted.recordAsWarning) {
      addStatusWarning(raw);
    }
  });

  next.onDidChangeState(event => {
    if (client !== next) return;
    if (event.newState === State.Starting) {
      updateStatusBar(isRestart ? "restarting" : "starting");
    } else if (event.newState === State.Running) {
      clearSlowStartTimer();
      clearSlowStartWarning();
      updateStatusBar("ready");
    } else if (event.newState === State.Stopped) {
      clearSlowStartTimer();
      updateStatusBar("stopped");
    }
  });

  try {
    await next.start();
    if (client === next) {
      clearSlowStartTimer();
      clearSlowStartWarning();
      const elapsedMs = Date.now() - (startupStartedAt ?? Date.now());
      logLine(`Haxeon language server ready in ${elapsedMs} ms.`);
      updateStatusBar("ready");
      if (configuration) sendActiveConfiguration(next);
    }
  } catch (error) {
    clearSlowStartTimer();
    if (client === next) client = undefined;
    disposeWatchers();
    try { await next.dispose(); } catch { /* already failed to start */ }
    const message = error instanceof Error ? error.message : String(error);
    logLine(`[client error] Failed to start Haxeon language server: ${message}`);
    if (isTimeoutMessage(message)) {
      logLine(
        "  Action: Verify the binary starts cleanly (`haxeon lsp`), check workspace manifests, "
        + "or set \"haxeon.configuration\" to narrow a large monorepo."
      );
    }
    addStatusWarning(message);
    updateStatusBar("error", message);
    offerErrorActions(`Could not start the Haxeon language server: ${message}`, "haxeon.server");
  }
}

function restartServer(reason: string): Promise<void> {
  restarting = restarting.then(() => startClient(reason), () => startClient(reason));
  return restarting;
}

export async function activate(context: vscode.ExtensionContext): Promise<void> {
  outputChannel = vscode.window.createOutputChannel("Haxeon Language Server");
  statusBarItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 0);
  statusBarItem.command = "haxeon.restartServer";
  refreshWorkspaceContext();
  updateStatusBar("stopped");
  statusBarItem.show();

  registerDebugger(context);
  registerTaskProvider(context);
  registerTestExplorer(context);
  context.subscriptions.push(
    outputChannel,
    statusBarItem,
    vscode.commands.registerCommand("haxeon.restartServer", () => restartServer("manual command")),
    vscode.workspace.onDidChangeConfiguration(event => {
      if (event.affectsConfiguration("haxeon.server")) {
        void restartServer("configuration changed (haxeon.server)");
      } else if (event.affectsConfiguration("haxeon.configuration")) {
        if (client) sendActiveConfiguration(client);
        else {
          refreshWorkspaceContext();
          applyStatusBar();
        }
      }
    }),
    vscode.workspace.onDidChangeWorkspaceFolders(() => {
      const {folders, manifests} = refreshWorkspaceContext();
      logLine(
        `Workspace folders updated: ${folders.length > 0 ? folders.join(", ") : "(none)"}`
        + `; manifests: ${manifests.length > 0 ? manifests.join(", ") : "(none at root)"}`
      );
      applyStatusBar();
    }),
    vscode.commands.registerCommand("haxeon.profiler.open", async () => {
      if (!client) {
        void vscode.window.showErrorMessage("The Haxeon language server is not running. Run 'Haxeon: Restart Language Server' after fixing haxeon.server.path.");
        return;
      }
      ProfilerPanel.show(context, client);
    }),
    vscode.commands.registerCommand("haxeon.profiler.setToken", async () => {
      const token = await vscode.window.showInputBox({title: "Haxeon diagnostics token", password: true, ignoreFocusOut: true});
      if (token) await context.secrets.store("haxeon.profiler.token", token);
    }),
    vscode.commands.registerCommand("haxeon.profiler.clearToken", () => context.secrets.delete("haxeon.profiler.token"))
  );
  // startClient reports failures itself, so a missing server does not abort activation.
  await restartServer("startup");
}

export async function deactivate(): Promise<void> {
  await restarting.catch(() => undefined);
  await stopClient();
}
