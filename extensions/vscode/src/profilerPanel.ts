import * as vscode from "vscode";
import {LanguageClient} from "vscode-languageclient/node";
import {spawn} from "child_process";
import {createWriteStream, promises as fs} from "fs";
import * as path from "path";
import {createInterface} from "readline";
import type {Capture, CaptureEvent, HostMessage, ProfilerSnapshot, RevisionMarker} from "./profilerMessages";

/** A message from the webview; validated field by field, since the webview is not trusted. */
type Message = {type: string; [key: string]: unknown};

const commands = new Set(["connect", "start", "pause", "reset", "disconnect"]);
const exportFormats = new Set(["folded", "perfetto"]);

/** Captured stderr kept for error messages; bounded so a chatty tool cannot exhaust memory. */
const stderrLimit = 64 * 1024;

/**
 * Runs a tool and hands each stdout line to `onLine`, or pipes stdout to `output`.
 * Unlike execFile there is no maxBuffer: output is streamed, never held whole.
 */
function runTool(command: string, args: string[], sink: {onLine?: (line: string) => void; output?: string}): Promise<void> {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {stdio: ["ignore", "pipe", "pipe"], windowsHide: true});
    let stderr = "";
    let settled = false;
    const fail = (error: Error) => {
      if (settled) return;
      settled = true;
      child.kill();
      reject(error);
    };
    child.stderr.setEncoding("utf8").on("data", (chunk: string) => {
      if (stderr.length < stderrLimit) stderr += chunk.slice(0, stderrLimit - stderr.length);
    });
    let outputDone: Promise<void> = Promise.resolve();
    if (sink.output) {
      const file = createWriteStream(sink.output);
      outputDone = new Promise((done, failed) => { file.once("finish", done); file.once("error", failed); });
      outputDone.catch(fail);
      child.stdout.pipe(file);
    } else if (sink.onLine) {
      createInterface({input: child.stdout, crlfDelay: Infinity}).on("line", sink.onLine);
    } else child.stdout.resume();
    child.once("error", fail);
    child.once("close", (code, signal) => {
      if (settled) return;
      if (code !== 0) {
        fail(new Error(`${path.basename(command)} failed (${signal ?? `exit code ${code}`})${stderr.trim() ? `: ${stderr.trim()}` : ""}`));
        return;
      }
      outputDone.then(() => { if (!settled) { settled = true; resolve(); } }, fail);
    });
  });
}

/** Reads a file through a sliding window so record headers can be scanned without loading the whole file. */
class WindowReader {
  private window = Buffer.alloc(0);
  private start = 0;

  constructor(private readonly file: fs.FileHandle, private readonly windowSize = 1 << 20) {}

  async read(position: number, length: number): Promise<Buffer | undefined> {
    if (position < this.start || position + length > this.start + this.window.length) {
      const buffer = Buffer.alloc(Math.max(length, this.windowSize));
      const {bytesRead} = await this.file.read(buffer, 0, buffer.length, position);
      this.window = buffer.subarray(0, bytesRead);
      this.start = position;
    }
    const offset = position - this.start;
    return offset + length <= this.window.length ? this.window.subarray(offset, offset + length) : undefined;
  }
}

export class ProfilerPanel {
  private static current: ProfilerPanel | undefined;
  private readonly panel: vscode.WebviewPanel;
  private readonly disposables: vscode.Disposable[] = [];
  private reconnectTimer: NodeJS.Timeout | undefined;
  private reconnectDelay = 500;
  private desiredConnected = false;
  private desiredRunning = false;
  private sampleRate = 250;
  private allocationInterval = 0;
  private recording = false;
  private disposed = false;

  static show(context: vscode.ExtensionContext, client: LanguageClient): void {
    if (this.current) {
      this.current.panel.reveal();
      return;
    }
    this.current = new ProfilerPanel(context, client);
  }

  /** Closes the panel, e.g. when the language server it talks to is stopped. */
  static closeCurrent(): void {
    this.current?.panel.dispose();
  }

  private constructor(private readonly context: vscode.ExtensionContext, private readonly client: LanguageClient) {
    this.panel = vscode.window.createWebviewPanel("haxeonProfiler", "Haxeon Realtime Profiler", vscode.ViewColumn.Beside,
      {enableScripts: true, retainContextWhenHidden: true, localResourceRoots: [vscode.Uri.joinPath(context.extensionUri, "dist")]});
    const script = this.panel.webview.asWebviewUri(vscode.Uri.joinPath(this.context.extensionUri, "dist", "profilerWebview.js"));
    this.panel.webview.html = html(this.panel.webview, script);
    this.disposables.push(
      client.onNotification("haxeon/profilerSnapshot", value => this.snapshot(value)),
      client.onNotification("haxeon/profilerMetadataChanged", value => this.post({type: "revision", value: value as RevisionMarker})),
      this.panel.webview.onDidReceiveMessage(message => this.receive(message as Message)),
      this.panel.onDidDispose(() => this.dispose())
    );
  }

  private post(message: HostMessage): void {
    if (this.disposed) return;
    void this.panel.webview.postMessage(message);
  }

  private async receive(message: Message): Promise<void> {
    try {
      await this.handle(message);
    } catch (error) {
      this.post({type: "error", value: error instanceof Error ? error.message : String(error)});
    }
  }

  private async handle(message: Message): Promise<void> {
    if (this.disposed || typeof message !== "object" || message === null) return;
    if (message.type === "openSource") {
      const file = String(message.file ?? "");
      const line = Number(message.line ?? 1);
      if (!file) return;
      const root = vscode.workspace.workspaceFolders?.[0]?.uri;
      const uri = root && !path.isAbsolute(file) ? vscode.Uri.joinPath(root, file) : vscode.Uri.file(file);
      const editor = await vscode.window.showTextDocument(uri, {preview: true});
      const position = new vscode.Position(Number.isFinite(line) ? Math.max(0, line - 1) : 0, 0);
      editor.selection = new vscode.Selection(position, position);
      editor.revealRange(new vscode.Range(position, position), vscode.TextEditorRevealType.InCenterIfOutsideViewport);
      return;
    }
    if (message.type === "capture") {
      if (!this.recording) {
        const uri = await vscode.window.showSaveDialog({filters: {"HashLink profile": ["hlpc"]}, defaultUri: vscode.Uri.file("profile.hlpc")});
        if (!uri || this.disposed) return;
        this.recording = await this.execute("captureStart", {type: "command", path: uri.fsPath});
      } else if (await this.execute("captureStop")) this.recording = false;
      this.post({type: "recording", active: this.recording});
      return;
    }
    if (message.type === "openCapture" || message.type === "compareCapture") {
      const count = message.type === "compareCapture" ? 2 : 1;
      const uris = await vscode.window.showOpenDialog({canSelectMany: count === 2, filters: {"HashLink profile": ["hlpc"]}});
      if (!uris || uris.length !== count || this.disposed) return;
      const start = Number(message.startMs ?? 0), end = Number(message.endMs ?? Number.MAX_SAFE_INTEGER);
      const captures = await Promise.all(uris.map(uri => this.readCapture(uri,
        Number.isFinite(start) ? start : 0, Number.isFinite(end) ? end : Number.MAX_SAFE_INTEGER)));
      this.post({type: count === 2 ? "comparison" : "offline", captures});
      return;
    }
    if (message.type === "exportCapture") {
      const format = String(message.format);
      if (!exportFormats.has(format)) return;
      const source = await vscode.window.showOpenDialog({canSelectMany: false, filters: {"HashLink profile": ["hlpc"]}});
      if (!source?.[0] || this.disposed) return;
      const extension = format === "perfetto" ? "json" : "folded";
      const target = await vscode.window.showSaveDialog({filters: {[format]: [extension]}});
      if (!target || this.disposed) return;
      const args = ["export", "--format", format];
      const start = Number(message.startMs), end = Number(message.endMs);
      if (Number.isFinite(start) && Number.isFinite(end) && end > start) args.push("--start-ms", String(Math.max(0, Math.floor(start))), "--end-ms", String(Math.ceil(end)));
      if (format === "perfetto") args.push("--output", toolPath(target.fsPath));
      args.push(toolPath(source[0].fsPath));
      await runTool(this.hlprof(source[0]), args, format === "folded" ? {output: target.fsPath} : {});
      return;
    }
    const command = String(message.command ?? "");
    if (!commands.has(command)) return;
    if (command === "connect") this.desiredConnected = true;
    if (command === "start") {
      this.desiredConnected = true;
      this.desiredRunning = true;
      this.sampleRate = finiteOr(message.sampleRate, 250);
      this.allocationInterval = finiteOr(message.allocationInterval, 0);
    }
    if (command === "pause") this.desiredRunning = false;
    if (command === "disconnect") {
      this.desiredConnected = false;
      this.desiredRunning = false;
      this.clearReconnect();
    }
    await this.execute(command, message);
  }

  private async execute(command: string, message: Message = {type: "command"}): Promise<boolean> {
    const config = vscode.workspace.getConfiguration("haxeon.profiler", vscode.workspace.workspaceFolders?.[0]?.uri);
    const token = await this.context.secrets.get("haxeon.profiler.token");
    const options = command === "connect" ? {host: config.get("host"), port: config.get("port"), token}
      : command === "start" ? {sampleRate: finiteOr(message.sampleRate, this.sampleRate), allocationInterval: finiteOr(message.allocationInterval, this.allocationInterval), pollIntervalMs: 100} : {};
    if (command === "captureStart") Object.assign(options, {path: String(message.path)});
    try {
      const value = await this.client.sendRequest("workspace/executeCommand", {command: `haxeon.profiler.${command}`, arguments: [options]});
      if (this.disposed) return true;
      this.post({type: "snapshot", value: value as ProfilerSnapshot | null});
      if (command === "connect" || command === "start") this.post({type: "connection", state: "connected"});
      return true;
    } catch (error) {
      if (this.disposed) return false;
      this.post({type: "error", value: String(error)});
      if (this.desiredConnected) this.scheduleReconnect();
      return false;
    }
  }

  private hlprof(scope?: vscode.Uri): string {
    const folder = scope ? vscode.workspace.getWorkspaceFolder(scope)?.uri : undefined;
    return vscode.workspace.getConfiguration("haxeon.profiler", folder).get("hlprofPath", "hlprof-live");
  }

  private async readCapture(uri: vscode.Uri, startMs: number, endMs: number): Promise<Capture> {
    const file = uri.fsPath;
    const args = ["export", "--format", "folded", "--start-ms", String(Math.max(0, Math.floor(startMs))), "--end-ms", String(Math.ceil(Math.max(startMs, endMs))), toolPath(file)];
    const stacks: Capture["stacks"] = [];
    await runTool(this.hlprof(uri), args, {onLine: line => {
      const split = line.lastIndexOf(" ");
      if (split <= 0) return;
      const samples = Number(line.slice(split + 1));
      if (Number.isFinite(samples)) stacks.push({frames: line.slice(0, split).split(";"), samples});
    }});
    return {path: file, stacks, timeline: await scanTimeline(file)};
  }

  private snapshot(value: unknown): void {
    if (this.disposed) return;
    this.post({type: "snapshot", value: value as ProfilerSnapshot | null});
    const snapshot = (value ?? {}) as ProfilerSnapshot;
    if (snapshot.state === "failed" || snapshot.error) this.scheduleReconnect();
    else if (snapshot.state === "running") { this.reconnectDelay = 500; this.post({type: "connection", state: "connected"}); }
  }

  private scheduleReconnect(): void {
    if (this.disposed || !this.desiredConnected || this.reconnectTimer) return;
    const delay = this.reconnectDelay;
    this.reconnectDelay = Math.min(10000, delay * 2);
    this.post({type: "connection", state: "reconnecting", delay});
    this.reconnectTimer = setTimeout(async () => {
      this.reconnectTimer = undefined;
      if (this.disposed || !this.desiredConnected) return;
      const connected = await this.execute("connect");
      if (this.disposed) return;
      const running = connected && (!this.desiredRunning || await this.execute("start", {type: "command", sampleRate: this.sampleRate, allocationInterval: this.allocationInterval}));
      if (this.disposed) return;
      if (running) {
        this.reconnectDelay = 500;
        this.post({type: "connection", state: "reconnected", gap: true});
      } else this.scheduleReconnect();
    }, delay);
  }

  private clearReconnect(): void {
    if (this.reconnectTimer) clearTimeout(this.reconnectTimer);
    this.reconnectTimer = undefined;
  }

  private dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.desiredConnected = false;
    this.desiredRunning = false;
    if (ProfilerPanel.current === this) ProfilerPanel.current = undefined;
    this.clearReconnect();
    if (this.recording) {
      // Best effort: the capture file stays open in the runtime until it is stopped.
      void this.execute("captureStop").then(stopped => { if (stopped) this.recording = false; });
    }
    for (const disposable of this.disposables.splice(0)) disposable.dispose();
  }
}

function finiteOr(value: unknown, fallback: number): number {
  const number = Number(value ?? fallback);
  return Number.isFinite(number) ? number : fallback;
}

/**
 * hlprof-live rejects "--" and treats any argument starting with "-" as an option,
 * so file arguments must be absolute paths (which never start with "-").
 */
function toolPath(file: string): string {
  if (!path.isAbsolute(file)) throw new Error(`Expected an absolute capture path, got ${file}`);
  return file;
}

/** Scans .hlpc record headers for timeline events, reading only headers and the few payload bytes needed. */
async function scanTimeline(file: string): Promise<CaptureEvent[]> {
  const timeline: CaptureEvent[] = [];
  const handle = await fs.open(file, "r");
  try {
    const size = (await handle.stat()).size;
    const reader = new WindowReader(handle);
    for (let at = 24; at + 16 <= size;) {
      const header = await reader.read(at, 16);
      if (!header) break;
      const type = header.readUInt32LE(0), length = header.readUInt32LE(4), ns = Number(header.readBigUInt64LE(8));
      at += 16;
      if (at + length > size) break;
      if (type === 4) timeline.push({type: "metadata", ms: ns / 1e6});
      if (type === 17 && length >= 16) {
        const payload = await reader.read(at + 8, 4);
        if (!payload) break;
        timeline.push({type: "samples", ms: ns / 1e6, bytes: payload.readUInt32LE(0)});
      }
      at += length;
    }
  } finally {
    await handle.close();
  }
  return timeline;
}

function html(webview: vscode.Webview, script: vscode.Uri): string {
  return `<!doctype html><html><head><meta charset="UTF-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${webview.cspSource} 'unsafe-inline'; script-src ${webview.cspSource};"><style>
  body{font-family:var(--vscode-font-family);color:var(--vscode-foreground);padding:12px}button,input,select{margin-right:6px}.toolbar,.health{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-bottom:12px}.health span{padding:3px 7px;background:var(--vscode-badge-background);color:var(--vscode-badge-foreground);border-radius:3px}.timeline{margin:8px 0 14px}.timeline canvas{width:100%;height:230px;border:1px solid var(--vscode-panel-border);cursor:crosshair}.timeline-head{display:flex;gap:8px;align-items:center}.layout{display:grid;grid-template-columns:1fr 1fr;gap:16px}.pane{min-width:0}.tree-row,.flame{cursor:pointer;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.tree-row:hover,.flame:hover{outline:1px solid var(--vscode-focusBorder)}.regression{color:var(--vscode-testing-iconFailed)}.improvement{color:var(--vscode-testing-iconPassed)}.flame-row{display:flex;height:25px;gap:1px;margin-bottom:1px}.flame{box-sizing:border-box;padding:4px;background:var(--vscode-charts-blue);color:var(--vscode-editor-background);min-width:2px}.marker{color:var(--vscode-descriptionForeground)}#error{color:var(--vscode-errorForeground)}</style></head><body>
  <div class="toolbar"><button data-command="connect">Connect</button><button data-command="start">Start</button><button data-command="pause">Pause</button><button data-command="reset">Reset</button><button id="capture">Record</button><button id="openCapture">Open</button><button id="compareCapture">Compare</button><button data-export="folded">Export folded</button><button data-export="perfetto">Export Perfetto</button><label>CPU Hz <input id="rate" type="number" min="1" max="100000" value="250"></label><label>sample 1/N allocations <input id="allocationInterval" type="number" min="0" max="100000000" value="0"></label><label>range ms <input id="startMs" type="number" min="0" value="0"></label><label>to <input id="endMs" type="number" min="0" value="9007199254740991"></label><select id="mode"><option value="cpu">CPU samples</option><option value="alloc">Allocated bytes</option></select><select id="thread"><option value="all">All threads</option></select><select id="revision"><option value="all">All revisions</option></select></div>
  <div id="connection" class="marker">Disconnected</div><div id="health" class="health"></div><div id="markers"></div><div id="error"></div><section class="timeline"><div class="timeline-head"><h3>Runtime timeline</h3><span id="selection" class="marker">Drag to select a time range</span><button id="clearRange">Clear range</button></div><canvas id="timeline"></canvas></section><div class="layout"><section><h3>Call tree</h3><div id="tree"></div></section><section><h3>Flame graph</h3><div id="flame"></div></section></div>
  <script src="${script}"></script></body></html>`;
}
