import {readdirSync} from "node:fs";
import * as path from "node:path";

/** Glob patterns watched by the client so edits notify the server even before dynamic registration. */
export const WATCHED_FILE_PATTERNS: readonly string[] = [
  "**/*.workspace.toml",
  "**/haxeon.toml",
  "**/haxeon.json",
  "**/*.hx",
  "**/*.hxon"
];

/** Delay after which an unfinished LSP startup emits a non-fatal diagnostic warning. */
export const SLOW_START_WARNING_MS = 10_000;

export const MAX_STATUS_WARNINGS = 5;
const MAX_WARNING_LENGTH = 240;

export type LspLifecycleState = "starting" | "restarting" | "ready" | "stopped" | "error";

export interface StatusBarSnapshot {
  state: LspLifecycleState;
  detail?: string;
  serverPath?: string;
  serverRealPath?: string;
  serverArgs?: readonly string[];
  workspaceFolders: readonly string[];
  manifests: readonly string[];
  configuration?: string;
  warnings: readonly string[];
}

export interface StatusBarView {
  text: string;
  tooltip: string;
}

export interface FormattedServerMessage {
  severity: "error" | "warn" | "info" | "log" | "debug";
  logLine: string;
  recordAsWarning: boolean;
}

function truncateLine(text: string, maxLength: number): string {
  const collapsed = text.replace(/\s+/g, " ").trim();
  if (collapsed.length <= maxLength) return collapsed;
  return `${collapsed.slice(0, maxLength - 1)}…`;
}

/** Records a warning/error message for the status bar tooltip, deduplicating and bounding length. */
export function recordStatusWarning(
  warnings: readonly string[],
  rawMessage: string,
  maxItems: number = MAX_STATUS_WARNINGS
): string[] {
  const normalized = truncateLine(rawMessage, MAX_WARNING_LENGTH);
  if (!normalized) return [...warnings];
  const next = warnings.filter(entry => entry !== normalized);
  next.push(normalized);
  return next.length > maxItems ? next.slice(next.length - maxItems) : next;
}

/** Shallowly detects root-level Haxeon project/workspace manifests in each workspace folder. */
export function detectWorkspaceManifests(
  workspaceFolders: readonly string[],
  readDir: (dir: string) => string[] = dir => readdirSync(dir)
): string[] {
  const found: string[] = [];
  for (const folder of workspaceFolders) {
    let entries: string[];
    try {
      entries = readDir(folder);
    } catch {
      continue;
    }
    const base = path.posix.basename(folder.replace(/\\/g, "/")) || folder;
    for (const entry of entries) {
      if (
        entry === "haxeon.toml"
        || entry === "haxeon.json"
        || entry.endsWith(".workspace.toml")
        || entry.endsWith(".workspace.json")
      ) {
        found.push(workspaceFolders.length > 1 ? `${base}/${entry}` : entry);
      }
    }
  }
  found.sort((a, b) => a.localeCompare(b));
  return found;
}

/** Returns the first workspace folder as server cwd (avoids "/" when VS Code is GUI-launched on macOS). */
export function resolveServerCwd(workspaceFolders: readonly string[]): string | undefined {
  return workspaceFolders.length > 0 ? workspaceFolders[0] : undefined;
}

/** Renders the VS Code status bar item text and multi-line plain-text tooltip for an LSP lifecycle snapshot. */
export function renderStatusBar(snapshot: StatusBarSnapshot): StatusBarView {
  let text: string;
  let stateLine: string;

  switch (snapshot.state) {
    case "starting":
      text = "$(sync~spin) Haxeon: Starting…";
      stateLine = "Haxeon language server: Starting…";
      break;
    case "restarting":
      text = "$(sync~spin) Haxeon: Restarting…";
      stateLine = "Haxeon language server: Restarting…";
      break;
    case "ready":
      text = snapshot.warnings.length > 0 ? "$(warning) Haxeon: Ready" : "$(check) Haxeon: Ready";
      stateLine = "Haxeon language server: Ready";
      break;
    case "stopped":
      text = "$(circle-slash) Haxeon: Stopped";
      stateLine = "Haxeon language server: Stopped";
      break;
    case "error":
      text = "$(error) Haxeon: Error";
      stateLine = "Haxeon language server: Error";
      break;
  }

  const lines: string[] = [stateLine];
  if (snapshot.detail) {
    lines.push(`Detail: ${truncateLine(snapshot.detail, MAX_WARNING_LENGTH)}`);
  }

  if (snapshot.serverPath) {
    const targetSuffix = snapshot.serverRealPath && snapshot.serverRealPath !== snapshot.serverPath
      ? ` -> ${snapshot.serverRealPath}`
      : "";
    lines.push(`Server: ${snapshot.serverPath}${targetSuffix}`);
  }
  if (snapshot.serverArgs && snapshot.serverArgs.length > 0) {
    lines.push(`Args: ${snapshot.serverArgs.join(" ")}`);
  }

  if (snapshot.workspaceFolders.length === 0) {
    lines.push("Workspace: (none)");
  } else if (snapshot.workspaceFolders.length === 1) {
    lines.push(`Workspace: ${snapshot.workspaceFolders[0]}`);
  } else {
    lines.push(`Workspaces: ${snapshot.workspaceFolders.join(", ")}`);
  }

  if (snapshot.workspaceFolders.length > 0) {
    lines.push(
      snapshot.manifests.length > 0
        ? `Manifests: ${snapshot.manifests.join(", ")}`
        : "Manifests: (none at root; server searches subdirectories)"
    );
  }

  if (snapshot.configuration) {
    lines.push(`Configuration: ${snapshot.configuration}`);
  }

  if (snapshot.warnings.length > 0) {
    lines.push("Warnings:");
    for (const warning of snapshot.warnings) {
      lines.push(`  - ${warning}`);
    }
  }

  lines.push("Click to restart language server.");
  return {text, tooltip: lines.join("\n")};
}

/** Formats an LSP `window/showMessage` or `window/logMessage` payload for output-channel logging and status tracking. */
export function formatServerMessage(
  source: "showMessage" | "logMessage",
  type: number | undefined,
  rawMessage: string
): FormattedServerMessage {
  const prefix = source === "showMessage" ? "server" : "lsp";
  switch (type) {
    case 1:
      return {severity: "error", logLine: `[${prefix} error] ${rawMessage}`, recordAsWarning: true};
    case 2:
      return {severity: "warn", logLine: `[${prefix} warn] ${rawMessage}`, recordAsWarning: true};
    case 3:
      return {severity: "info", logLine: `[${prefix} info] ${rawMessage}`, recordAsWarning: false};
    case 5:
      return {severity: "debug", logLine: `[${prefix} debug] ${rawMessage}`, recordAsWarning: false};
    case 4:
    default:
      return {severity: "log", logLine: `[${prefix}] ${rawMessage}`, recordAsWarning: false};
  }
}

/** Whether an error message likely indicates an initialization/request timeout. */
export function isTimeoutMessage(message: string): boolean {
  return /\btimed?\s*out\b|\btimeout\b/i.test(message);
}

/** Deduplicates simultaneous watched-file notifications from overlapping static and dynamic watchers. */
export function createWatchedFileDeduplicator(windowMs: number = 50): (uri: string, type: number, now?: number) => boolean {
  const recent = new Map<string, number>();
  return (uri: string, type: number, now: number = Date.now()): boolean => {
    for (const [key, seenAt] of recent) {
      if (now - seenAt > windowMs) recent.delete(key);
    }
    const key = `${type}:${uri}`;
    const previous = recent.get(key);
    if (previous !== undefined && now - previous <= windowMs) {
      return false;
    }
    recent.set(key, now);
    return true;
  };
}
