import {stat} from "node:fs/promises";
import {join} from "node:path";
import * as vscode from "vscode";
import {resolveCli} from "./cli";
import {findNearestProjectDir} from "./testExplorer";

const type = "haxeon";
const launch = {type, name: "Launch Haxeon", request: "launch"};

async function isFile(filePath: string): Promise<boolean> {
  return stat(filePath).then(file => file.isFile(), () => false);
}

async function hasProject(directory: string): Promise<boolean> {
  return (await isFile(join(directory, "haxeon.toml"))) || (await isFile(join(directory, "haxeon.json")));
}

export function registerDebugger(context: vscode.ExtensionContext): void {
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
        if (!configuration.cwd || (configuration.request === "launch" && !await hasProject(configuration.cwd))) {
          void vscode.window.showErrorMessage("Open a project folder containing haxeon.toml or haxeon.json, or set the debug configuration's cwd.");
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
