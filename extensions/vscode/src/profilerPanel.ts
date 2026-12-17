import * as vscode from "vscode";
import {LanguageClient} from "vscode-languageclient/node";
import {spawn} from "child_process";
import {randomBytes} from "crypto";
import {createWriteStream, promises as fs} from "fs";
import * as path from "path";
import {createInterface} from "readline";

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
      {enableScripts: true, retainContextWhenHidden: true});
    this.panel.webview.html = html(this.panel.webview);
    this.disposables.push(
      client.onNotification("haxeon/profilerSnapshot", value => this.snapshot(value)),
      client.onNotification("haxeon/profilerMetadataChanged", value => this.post({type: "revision", value})),
      this.panel.webview.onDidReceiveMessage(message => this.receive(message as Message)),
      this.panel.onDidDispose(() => this.dispose())
    );
  }

  private post(message: Message): void {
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
      this.post({type: "snapshot", value});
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

  private async readCapture(uri: vscode.Uri, startMs: number, endMs: number): Promise<unknown> {
    const file = uri.fsPath;
    const args = ["export", "--format", "folded", "--start-ms", String(Math.max(0, Math.floor(startMs))), "--end-ms", String(Math.ceil(Math.max(startMs, endMs))), toolPath(file)];
    const stacks: {frames: string[]; samples: number}[] = [];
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
    this.post({type: "snapshot", value});
    const snapshot = (value ?? {}) as {state?: string; error?: string};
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
async function scanTimeline(file: string): Promise<unknown[]> {
  const timeline: unknown[] = [];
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

function html(webview: vscode.Webview): string {
  const nonce = randomBytes(16).toString("base64");
  return `<!doctype html><html><head><meta charset="UTF-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src ${webview.cspSource} 'unsafe-inline'; script-src 'nonce-${nonce}'"><style>
  body{font-family:var(--vscode-font-family);color:var(--vscode-foreground);padding:12px}button,input,select{margin-right:6px}.toolbar,.health{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-bottom:12px}.health span{padding:3px 7px;background:var(--vscode-badge-background);color:var(--vscode-badge-foreground);border-radius:3px}.timeline{margin:8px 0 14px}.timeline canvas{width:100%;height:230px;border:1px solid var(--vscode-panel-border);cursor:crosshair}.timeline-head{display:flex;gap:8px;align-items:center}.layout{display:grid;grid-template-columns:1fr 1fr;gap:16px}.pane{min-width:0}.tree-row,.flame{cursor:pointer;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.tree-row:hover,.flame:hover{outline:1px solid var(--vscode-focusBorder)}.regression{color:var(--vscode-testing-iconFailed)}.improvement{color:var(--vscode-testing-iconPassed)}.flame-row{display:flex;height:25px;gap:1px;margin-bottom:1px}.flame{box-sizing:border-box;padding:4px;background:var(--vscode-charts-blue);color:var(--vscode-editor-background);min-width:2px}.marker{color:var(--vscode-descriptionForeground)}#error{color:var(--vscode-errorForeground)}</style></head><body>
  <div class="toolbar"><button data-command="connect">Connect</button><button data-command="start">Start</button><button data-command="pause">Pause</button><button data-command="reset">Reset</button><button id="capture">Record</button><button id="openCapture">Open</button><button id="compareCapture">Compare</button><button data-export="folded">Export folded</button><button data-export="perfetto">Export Perfetto</button><label>CPU Hz <input id="rate" type="number" min="1" max="100000" value="250"></label><label>sample 1/N allocations <input id="allocationInterval" type="number" min="0" max="100000000" value="0"></label><label>range ms <input id="startMs" type="number" min="0" value="0"></label><label>to <input id="endMs" type="number" min="0" value="9007199254740991"></label><select id="mode"><option value="cpu">CPU samples</option><option value="alloc">Allocated bytes</option></select><select id="thread"><option value="all">All threads</option></select><select id="revision"><option value="all">All revisions</option></select></div>
  <div id="connection" class="marker">Disconnected</div><div id="health" class="health"></div><div id="markers"></div><div id="error"></div><section class="timeline"><div class="timeline-head"><h3>Runtime timeline</h3><span id="selection" class="marker">Drag to select a time range</span><button id="clearRange">Clear range</button></div><canvas id="timeline"></canvas></section><div class="layout"><section><h3>Call tree</h3><div id="tree"></div></section><section><h3>Flame graph</h3><div id="flame"></div></section></div>
  <script nonce="${nonce}">${script()}</script></body></html>`;
}

function script(): string {
  return `const vscode=acquireVsCodeApi(),nodes=new Map(),filteredNodes=new Map(),markers=[],stackDefinitions=new Map();let samples=0,timelineSamples=[],gcTimeline=[],allocationSamples=[],selectedRange=null,dragStart=null;
function append(target,batch){if(batch)for(let i=0;i<batch.length;i++)target.push(batch[i])}
function replaceAll(target,items){target.length=0;append(target,items)}
function resetTimeline(){timelineSamples=[];gcTimeline=[];allocationSamples=[];selectedRange=null;filteredNodes.clear();document.getElementById('selection').textContent='Drag to select a time range'}
function addThreadSamples(n,threadId,weight){const t=(n.threadSamples||(n.threadSamples=[])).find(x=>x.threadId===threadId);if(t)t.samples+=weight;else n.threadSamples.push({threadId,samples:weight})}
function addNodeRevision(n,revision){if(revision==null)return;const r=n.revisions||(n.revisions=[]);if(!r.includes(revision))r.push(revision)}
document.querySelectorAll('[data-command]').forEach(b=>b.onclick=()=>vscode.postMessage({type:'command',command:b.dataset.command,sampleRate:Number(document.getElementById('rate').value),allocationInterval:Number(document.getElementById('allocationInterval').value)}));
const range=()=>({startMs:Number(document.getElementById('startMs').value),endMs:Number(document.getElementById('endMs').value)}),selectedExportRange=()=>{if(!selectedRange)return{};const b=timeBounds();return{startMs:(selectedRange[0]-b[0])*1000,endMs:(selectedRange[1]-b[0])*1000}};document.getElementById('capture').onclick=()=>vscode.postMessage({type:'capture'});document.getElementById('openCapture').onclick=()=>vscode.postMessage({type:'openCapture',...range()});document.getElementById('compareCapture').onclick=()=>vscode.postMessage({type:'compareCapture',...range()});document.querySelectorAll('[data-export]').forEach(b=>b.onclick=()=>vscode.postMessage({type:'exportCapture',format:b.dataset.export,...selectedExportRange()}));
document.getElementById('revision').onchange=render;
document.getElementById('mode').onchange=render;
document.getElementById('thread').onchange=()=>{if(selectedRange)rebuildRange();render()};
window.addEventListener('message',({data})=>{if(data.type==='error'){document.getElementById('error').textContent=data.value;return}if(data.type==='recording'){document.getElementById('capture').textContent=data.active?'Stop recording':'Record';return}if(data.type==='offline'||data.type==='comparison'){loadCaptures(data.captures);return}if(data.type==='connection'){document.getElementById('connection').textContent=data.state+(data.delay?' in '+data.delay+'ms':'')+(data.gap?' — sample gap after reconnect':'');return}if(data.type==='revision')markers.push(data.value);if(data.type==='snapshot'){const v=data.value||{},stream=v.timeline;if((v.samples||0)<samples){nodes.clear();stackDefinitions.clear();markers.length=0;resetTimeline()}samples=v.samples||0;if(nodes.size===0&&v.view?.flameGraph){v.view.flameGraph.forEach(n=>nodes.set(n.id,n));replaceAll(markers,v.view.revisionMarkers||[])}else if(v.viewDelta?.nodes)v.viewDelta.nodes.forEach(n=>nodes.set(n.id,n));if(stream){if(stream.reset){timelineSamples=[];gcTimeline=[];allocationSamples=[];stackDefinitions.clear();if(stream.gap)document.getElementById('selection').textContent='Timeline gap — retained window restarted'}(stream.stacks||[]).forEach(s=>stackDefinitions.set(s.key,s.frameDetails));append(timelineSamples,stream.samples);append(gcTimeline,stream.counters);append(allocationSamples,stream.allocations);if(timelineSamples.length>50000)timelineSamples.splice(0,timelineSamples.length-50000);if(allocationSamples.length>10000)allocationSamples.splice(0,allocationSamples.length-10000);if(gcTimeline.length>512)gcTimeline.splice(0,gcTimeline.length-512)}if(selectedRange)rebuildRange();updateHealth(v.viewDelta?.health||v.view?.health);}(data.value?.view?.revisionMarkers||[]).forEach(addRevision);if(data.value)addRevision(data.value);render()});
function loadCaptures(captures){nodes.clear();stackDefinitions.clear();resetTimeline();samples=0;const totals=new Map();captures.forEach((c,index)=>c.stacks.forEach(s=>{samples+=index?0:s.samples;const key=s.frames.join('>'),v=totals.get(key)||{a:0,b:0,frames:s.frames};index?v.b+=s.samples:v.a+=s.samples;totals.set(key,v)}));totals.forEach((v,key)=>{let parent='',depth=0;v.frames.forEach(name=>{const id=parent?parent+'>'+name:name,n=nodes.get(id)||{id,parentId:parent||null,name,depth,selfSamples:0,totalSamples:0,delta:0,revisions:[]};n.totalSamples+=v.a;n.delta+=(v.b||0)-v.a;n.confidence=Math.abs(n.delta)/Math.sqrt(Math.max(1,v.a+(v.b||0)));nodes.set(id,n);parent=id;depth++});if(parent)nodes.get(parent).selfSamples+=v.a});replaceAll(markers,captures[0].timeline.filter(e=>e.type==='metadata').map((e,i)=>({moduleId:'capture',oldRevision:i,newRevision:i+1,timestamp:e.ms})));document.getElementById('connection').textContent=captures.length===2?'Offline comparison (|z| ≥ 1.96 is statistically notable)':'Offline capture';render()}
function addRevision(m){if(!m||m.newRevision==null)return;const s=document.getElementById('revision');if(![...s.options].some(o=>o.value==String(m.newRevision)))s.add(new Option('Revision '+m.newRevision,String(m.newRevision)))}
function visible(n){const r=document.getElementById('revision').value,t=document.getElementById('thread').value;return (r==='all'||(n.revisions||[]).includes(Number(r)))&&(t==='all'||(n.threadSamples||[]).some(x=>x.threadId===Number(t)))}
function open(n){if(n.file)vscode.postMessage({type:'openSource',file:n.file,line:n.line})}
function render(){const started=performance.now(),allocationMode=document.getElementById('mode').value==='alloc',source=allocationMode?allocationNodes():selectedRange?filteredNodes:nodes,values=[...source.values()].filter(visible),shownSamples=[...source.values()].filter(n=>n.depth===0).reduce((n,v)=>n+v.totalSamples,0)||samples,tree=document.getElementById('tree');tree.textContent='';values.forEach(n=>{const d=document.createElement('div');d.className='tree-row '+(n.delta>0?'regression':n.delta<0?'improvement':'');d.style.paddingLeft=(n.depth*16)+'px';d.textContent=n.name+'  '+formatMetric(n.selfSamples,allocationMode)+'/'+formatMetric(n.totalSamples,allocationMode)+(n.delta?' Δ'+n.delta:'');d.title=((n.file||'')+(n.line?':'+n.line:''))+(n.delta?' comparison delta '+n.delta:'');d.onclick=()=>open(n);tree.appendChild(d)});const flame=document.getElementById('flame');flame.textContent='';const byDepth=[];for(const n of values){const d=Math.max(0,Number(n.depth)||0);(byDepth[d]||(byDepth[d]=[])).push(n)}for(let depth=0;depth<byDepth.length;depth++){const row=document.createElement('div');row.className='flame-row';(byDepth[depth]||[]).forEach(n=>{const d=document.createElement('div');d.className='flame';d.style.width=Math.max(1,n.totalSamples*100/Math.max(1,shownSamples))+'%';d.textContent=n.name+' '+formatMetric(n.totalSamples,allocationMode);d.onclick=()=>open(n);row.appendChild(d)});flame.appendChild(row)}const markerList=document.getElementById('markers');markerList.textContent='';for(const m of markers){const d=document.createElement('div');d.className='marker';d.textContent='↻ module '+m.moduleId+' revision '+m.oldRevision+' → '+m.newRevision;markerList.appendChild(d)}renderTimeline();const latency=document.getElementById('uiLatency');if(latency)latency.textContent='UI '+(performance.now()-started).toFixed(1)+' ms'}

function allocationNodes(){const result=new Map(),thread=document.getElementById('thread').value;allocationSamples.filter(s=>(!selectedRange||(s.timestamp>=selectedRange[0]&&s.timestamp<=selectedRange[1]))&&(thread==='all'||s.threadId===Number(thread))).forEach(s=>{let parent='',depth=0;const weight=Number(s.allocated)*s.interval;(s.frameDetails||[]).forEach(frame=>{const id=parent?parent+'>'+frame.stableKey:frame.stableKey,n=result.get(id)||{...frame,id,parentId:parent||null,depth,selfSamples:0,totalSamples:0,revisions:[],threadSamples:[]};addNodeRevision(n,frame.revision);addThreadSamples(n,s.threadId,weight);n.totalSamples+=weight;result.set(id,n);parent=id;depth++});if(parent)result.get(parent).selfSamples+=weight});return result}
function formatMetric(value,bytes){return bytes?formatBytes(value):value}

function rebuildRange(){filteredNodes.clear();if(!selectedRange)return;const thread=document.getElementById('thread').value;timelineSamples.filter(s=>s.timestamp>=selectedRange[0]&&s.timestamp<=selectedRange[1]&&(thread==='all'||s.threadId===Number(thread))).forEach(s=>{const frames=stackDefinitions.get(s.stackKey)||[];let parent='',depth=0;frames.forEach(frame=>{const id=parent?parent+'>'+frame.stableKey:frame.stableKey,n=filteredNodes.get(id)||{...frame,id,parentId:parent||null,depth,selfSamples:0,totalSamples:0,revisions:[],threadSamples:[]};addNodeRevision(n,frame.revision);addThreadSamples(n,s.threadId,1);n.totalSamples++;filteredNodes.set(id,n);parent=id;depth++});if(parent)filteredNodes.get(parent).selfSamples++})}

const canvas=document.getElementById('timeline');document.getElementById('clearRange').onclick=()=>{selectedRange=null;filteredNodes.clear();document.getElementById('selection').textContent='Drag to select a time range';render()};canvas.onpointerdown=e=>{dragStart=e.offsetX;canvas.setPointerCapture(e.pointerId)};canvas.onpointerup=e=>{if(dragStart==null||timelineSamples.length<2)return;const bounds=timeBounds(),a=timeAt(Math.min(dragStart,e.offsetX),bounds),b=timeAt(Math.max(dragStart,e.offsetX),bounds);dragStart=null;if(b>a){selectedRange=[a,b];document.getElementById('selection').textContent=((a-bounds[0])*1000).toFixed(0)+'–'+((b-bounds[0])*1000).toFixed(0)+' ms ('+((b-a)*1000).toFixed(0)+' ms)';rebuildRange();render()}};window.addEventListener('resize',renderTimeline);
function timeBounds(){let min=Infinity,max=-Infinity;const visit=t=>{if(t<min)min=t;if(t>max)max=t};for(let i=0;i<timelineSamples.length;i++)visit(timelineSamples[i].timestamp);for(let i=0;i<gcTimeline.length;i++)visit(gcTimeline[i].timestamp);return min<=max?[min,max]:[0,1]}
function timeAt(x,b){return b[0]+Math.max(0,Math.min(1,(x-58)/Math.max(1,canvas.clientWidth-68)))*(b[1]-b[0])}
function renderTimeline(){const dpr=devicePixelRatio||1,w=canvas.clientWidth||800,h=230;if(canvas.width!==w*dpr||canvas.height!==h*dpr){canvas.width=w*dpr;canvas.height=h*dpr}const c=canvas.getContext('2d');c.setTransform(dpr,0,0,dpr,0,0);c.clearRect(0,0,w,h);const textColor=getComputedStyle(document.body).color;if(!timelineSamples.length&&!gcTimeline.length){c.fillStyle=textColor;c.fillText('Waiting for telemetry…',12,24);return}const b=timeBounds(),x=t=>58+(t-b[0])/Math.max(.000001,b[1]-b[0])*(w-68),tracks=[{name:'heap',field:'heap',color:'#4ea1ff'},{name:'alloc/s',field:'allocated',rate:true,color:'#f0a33b'},{name:'collections',field:'collections',rate:true,color:'#55c271'},{name:'GC µs/s',field:'markMicros',rate:true,color:'#d66efd'}];tracks.forEach((track,i)=>{const top=6+i*52,bottom=top+39,values=gcTimeline.map((g,j)=>track.rate?(j?Math.max(0,(Number(g[track.field])-Number(gcTimeline[j-1][track.field]))/Math.max(.001,g.timestamp-gcTimeline[j-1].timestamp)):0):Number(g[track.field])||0);let max=1;for(let j=0;j<values.length;j++)if(values[j]>max)max=values[j];c.fillStyle=textColor;c.fillText(track.name,4,top+12);c.strokeStyle=track.color;c.beginPath();gcTimeline.forEach((g,j)=>{const px=x(g.timestamp),py=bottom-values[j]/max*31;j?c.lineTo(px,py):c.moveTo(px,py)});c.stroke()});if(selectedRange){c.fillStyle='rgba(100,150,255,.18)';c.fillRect(x(selectedRange[0]),0,x(selectedRange[1])-x(selectedRange[0]),h)}c.fillStyle=textColor;c.fillText('0 ms',58,h-4);c.fillText(Math.round((b[1]-b[0])*1000)+' ms',Math.max(60,w-65),h-4)}
function updateHealth(h){if(!h)return;const gc=(h.gcStats||[]).at(-1),items=['buffer '+Math.round((Number(h.bufferUtilization)||0)*100)+'%','rate '+h.requestedSampleRate+' Hz','stalls '+h.stalls,'GC samples '+(h.gcSamples||0)];if(gc)items.push('heap '+formatBytes(gc.heap),'allocated '+formatBytes(gc.allocated),'collections '+gc.collections);items.push('native symbols '+(h.nativeSymbolCount||0),'generated '+(h.generatedBytes||0)+' B','sent '+(h.sentBytes||0)+' B','metadata '+Number(h.metadataRefreshMs||0).toFixed(1)+' ms');const health=document.getElementById('health');health.textContent='';for(const text of items){const span=document.createElement('span');span.textContent=text;health.appendChild(span)}const latency=document.createElement('span');latency.id='uiLatency';latency.textContent='UI — ms';health.appendChild(latency);const s=document.getElementById('thread'),selected=s.value;(h.threads||[]).forEach(t=>{if(![...s.options].some(o=>o.value==String(t.id)))s.add(new Option(t.name,String(t.id)))});s.value=[...s.options].some(o=>o.value===selected)?selected:'all'}
function formatBytes(value){const n=Number(value||0);if(n<1024)return n+' B';if(n<1048576)return(n/1024).toFixed(1)+' KiB';return(n/1048576).toFixed(1)+' MiB'}
render();`;
}
