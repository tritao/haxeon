import * as vscode from "vscode";
import {LanguageClient, LanguageClientOptions, ServerOptions, State} from "vscode-languageclient/node";
import {ResolvedCli, resolveCli} from "./cli";
import {ProfilerPanel} from "./profilerPanel";
import {registerDebugger} from "./debug";
import {registerTestExplorer} from "./testExplorer";

let client: LanguageClient | undefined;
let outputChannel: vscode.OutputChannel | undefined;
let statusBarItem: vscode.StatusBarItem | undefined;
let restarting: Promise<void> = Promise.resolve();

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

function updateStatusBar(state: "starting" | "running" | "stopped" | "error", detail?: string): void {
  if (!statusBarItem) return;
  switch (state) {
    case "starting":
      statusBarItem.text = "$(sync~spin) Haxeon";
      statusBarItem.tooltip = "Starting Haxeon language server... Click to restart.";
      break;
    case "running":
      statusBarItem.text = "$(check) Haxeon";
      statusBarItem.tooltip = "Haxeon language server is running. Click to restart.";
      break;
    case "stopped":
      statusBarItem.text = "$(circle-slash) Haxeon";
      statusBarItem.tooltip = "Haxeon language server is stopped. Click to restart.";
      break;
    case "error":
      statusBarItem.text = "$(error) Haxeon";
      statusBarItem.tooltip = detail
        ? `Haxeon language server error: ${detail}. Click to restart.`
        : "Haxeon language server failed to start. Click to restart.";
      break;
  }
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
  const configuration = vscode.workspace.getConfiguration("haxeon").get<string>("configuration", "");
  void target.sendNotification("workspace/didChangeConfiguration", {
    settings: {haxeon: {configuration}}
  });
}

function createClient(resolved: ResolvedCli): LanguageClient {
  const config = vscode.workspace.getConfiguration("haxeon");
  const command =
    resolved.needsShell && /\s/.test(resolved.command) && !/^".*"$/.test(resolved.command)
      ? `"${resolved.command}"`
      : resolved.command;
  const serverOptions: ServerOptions = {
    command,
    args: config.get<string[]>("server.args", ["lsp"]),
    options: resolved.needsShell ? {shell: true} : undefined
  };
  const clientOptions: LanguageClientOptions = {
    documentSelector: [
      {scheme: "file", language: "haxeon"},
      {scheme: "untitled", language: "haxeon"},
      {scheme: "file", language: "hxon"},
      {scheme: "untitled", language: "hxon"}
    ],
    outputChannel
  };
  return new LanguageClient("haxeon", "Haxeon Language Server", serverOptions, clientOptions);
}

async function stopClient(): Promise<void> {
  const current = client;
  client = undefined;
  if (!current) return;
  ProfilerPanel.closeCurrent();
  try {
    await current.stop();
  } catch {
    // The server may never have started; there is nothing left to stop.
  }
  updateStatusBar("stopped");
}

async function startClient(): Promise<void> {
  await stopClient();
  const configuredPath = vscode.workspace.getConfiguration("haxeon").get<string>("server.path", "haxeon");
  const resolved = resolveCli(configuredPath, getWorkspaceFolderPaths());
  if (!resolved.found) {
    const detail = `Could not find Haxeon executable "${configuredPath}".`;
    outputChannel?.appendLine(detail);
    if (resolved.searched.length > 0) {
      outputChannel?.appendLine("Searched locations:");
      for (const candidate of resolved.searched) {
        outputChannel?.appendLine(`  - ${candidate}`);
      }
    }
    outputChannel?.appendLine("Install Haxeon or configure \"haxeon.server.path\" in VS Code settings.");
    updateStatusBar("error", detail);
    void vscode.window.showErrorMessage(
      `${detail} Install Haxeon or configure "haxeon.server.path" in Settings.`,
      "Open Settings",
      "Retry"
    ).then(action => {
      if (action === "Open Settings") void vscode.commands.executeCommand("workbench.action.openSettings", "haxeon.server.path");
      else if (action === "Retry") void restartServer();
    });
    return;
  }
  updateStatusBar("starting");
  const next = createClient(resolved);
  client = next;
  next.onDidChangeState(event => {
    if (client !== next) return;
    if (event.newState === State.Starting) updateStatusBar("starting");
    else if (event.newState === State.Running) updateStatusBar("running");
    else if (event.newState === State.Stopped) updateStatusBar("stopped");
  });
  try {
    await next.start();
    if (client === next) {
      updateStatusBar("running");
      const activeConfig = vscode.workspace.getConfiguration("haxeon").get<string>("configuration", "");
      if (activeConfig) sendActiveConfiguration(next);
    }
  } catch (error) {
    if (client === next) client = undefined;
    try { await next.dispose(); } catch { /* already failed to start */ }
    const message = error instanceof Error ? error.message : String(error);
    updateStatusBar("error", message);
    // Not awaited: activation and the restart queue must not wait for the user to dismiss the notification.
    void vscode.window.showErrorMessage(`Could not start the Haxeon language server: ${message}`, "Open Settings", "Retry")
      .then(action => {
        if (action === "Open Settings") void vscode.commands.executeCommand("workbench.action.openSettings", "haxeon.server");
        else if (action === "Retry") void restartServer();
      });
  }
}

function restartServer(): Promise<void> {
  restarting = restarting.then(startClient, startClient);
  return restarting;
}

export async function activate(context: vscode.ExtensionContext): Promise<void> {
  outputChannel = vscode.window.createOutputChannel("Haxeon Language Server");
  statusBarItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 0);
  statusBarItem.command = "haxeon.restartServer";
  updateStatusBar("stopped");
  statusBarItem.show();

  registerDebugger(context);
  registerTaskProvider(context);
  registerTestExplorer(context);
  context.subscriptions.push(
    outputChannel,
    statusBarItem,
    vscode.commands.registerCommand("haxeon.restartServer", () => restartServer()),
    vscode.workspace.onDidChangeConfiguration(event => {
      if (event.affectsConfiguration("haxeon.server")) void restartServer();
      else if (event.affectsConfiguration("haxeon.configuration") && client) sendActiveConfiguration(client);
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
  await restartServer();
}

export async function deactivate(): Promise<void> {
  await restarting.catch(() => undefined);
  await stopClient();
}
