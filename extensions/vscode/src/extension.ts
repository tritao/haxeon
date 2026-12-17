import * as vscode from "vscode";
import {LanguageClient, LanguageClientOptions, ServerOptions} from "vscode-languageclient/node";
import {ProfilerPanel} from "./profilerPanel";
import {registerDebugger} from "./debug";

let client: LanguageClient | undefined;
let restarting: Promise<void> = Promise.resolve();

function createClient(): LanguageClient {
  const config = vscode.workspace.getConfiguration("haxeon");
  const serverOptions: ServerOptions = {
    command: config.get<string>("server.path", "haxeon"),
    args: config.get<string[]>("server.args", ["lsp"])
  };
  const clientOptions: LanguageClientOptions = {documentSelector: [{scheme: "file", language: "haxe"}]};
  return new LanguageClient("haxeon", "Haxeon", serverOptions, clientOptions);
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
}

async function startClient(): Promise<void> {
  await stopClient();
  const next = createClient();
  client = next;
  try {
    await next.start();
  } catch (error) {
    if (client === next) client = undefined;
    try { await next.dispose(); } catch { /* already failed to start */ }
    const message = error instanceof Error ? error.message : String(error);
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
  registerDebugger(context);
  context.subscriptions.push(
    vscode.commands.registerCommand("haxeon.restartServer", () => restartServer()),
    vscode.workspace.onDidChangeConfiguration(event => {
      if (event.affectsConfiguration("haxeon.server")) void restartServer();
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
