// Profiler panel webview: receives snapshots from the extension host and draws the
// call tree, flame graph, revision markers, health bar and runtime timeline.

import type {
  AllocationSample, Capture, FrameDetail, GcCounter, HostMessage, ProfileNode, ProfilerHealth,
  ProfilerSnapshot, RevisionMarker, TimelineSample, WebviewMessage
} from "../profilerMessages";

declare function acquireVsCodeApi(): {postMessage(message: WebviewMessage): void};

const vscode = acquireVsCodeApi();

/** Retained telemetry window; older entries are dropped. */
const maxTimelineSamples = 50000;
const maxAllocationSamples = 10000;
const maxGcCounters = 512;

/** Left gutter (track labels) and right margin of the timeline plot, in CSS pixels. */
const plotLeft = 58;
const plotMargin = 68;
const timelineHeight = 230;

function element<T extends HTMLElement = HTMLElement>(id: string): T {
  const found = document.getElementById(id);
  if (!found) throw new Error(`Profiler webview is missing #${id}`);
  return found as T;
}

const ui = {
  rate: element<HTMLInputElement>("rate"),
  allocationInterval: element<HTMLInputElement>("allocationInterval"),
  startMs: element<HTMLInputElement>("startMs"),
  endMs: element<HTMLInputElement>("endMs"),
  capture: element<HTMLButtonElement>("capture"),
  openCapture: element<HTMLButtonElement>("openCapture"),
  compareCapture: element<HTMLButtonElement>("compareCapture"),
  clearRange: element<HTMLButtonElement>("clearRange"),
  mode: element<HTMLSelectElement>("mode"),
  thread: element<HTMLSelectElement>("thread"),
  revision: element<HTMLSelectElement>("revision"),
  connection: element("connection"),
  health: element("health"),
  markers: element("markers"),
  error: element("error"),
  selection: element("selection"),
  tree: element("tree"),
  flame: element("flame"),
  canvas: element<HTMLCanvasElement>("timeline")
};

const rangeHint = "Drag to select a time range";

// Profile state.
const nodes = new Map<string, ProfileNode>();
/** Call tree rebuilt from timeline samples inside the selected range. */
const filteredNodes = new Map<string, ProfileNode>();
const markers: RevisionMarker[] = [];
const stackDefinitions = new Map<string, FrameDetail[]>();
let samples = 0;
let timelineSamples: TimelineSample[] = [];
let gcTimeline: GcCounter[] = [];
let allocationSamples: AllocationSample[] = [];
/** Selected [start, end] in timeline timestamps (seconds). */
let selectedRange: [number, number] | null = null;
let dragStart: number | null = null;

// Render scheduling: snapshots arrive at ~10 Hz, often in bursts; draw at most once per frame.
let renderPending = false;
let timelinePending = false;
let rangeDirty = false;
let frameRequested = false;

function scheduleRender(): void {
  renderPending = true;
  requestFrame();
}

function scheduleTimeline(): void {
  timelinePending = true;
  requestFrame();
}

function requestFrame(): void {
  if (frameRequested) return;
  frameRequested = true;
  requestAnimationFrame(() => {
    frameRequested = false;
    if (renderPending) render();
    else if (timelinePending) renderTimeline();
    renderPending = timelinePending = false;
  });
}

/** Marks the range call tree stale; it is rebuilt once at the next render. */
function invalidateRange(): void {
  if (selectedRange) rangeDirty = true;
}

function append<T>(target: T[], batch: readonly T[] | undefined): void {
  if (batch) for (let i = 0; i < batch.length; i++) target.push(batch[i]);
}

function replaceAll<T>(target: T[], items: readonly T[]): void {
  target.length = 0;
  append(target, items);
}

function trim<T>(items: T[], limit: number): void {
  if (items.length > limit) items.splice(0, items.length - limit);
}

function resetTimeline(): void {
  timelineSamples = [];
  gcTimeline = [];
  allocationSamples = [];
  selectedRange = null;
  rangeDirty = false;
  filteredNodes.clear();
  ui.selection.textContent = rangeHint;
}

function addThreadSamples(node: ProfileNode, threadId: number, weight: number): void {
  const threads = node.threadSamples ??= [];
  const existing = threads.find(t => t.threadId === threadId);
  if (existing) existing.samples += weight;
  else threads.push({threadId, samples: weight});
}

function addNodeRevision(node: ProfileNode, revision: number | null | undefined): void {
  if (revision == null) return;
  const revisions = node.revisions ??= [];
  if (!revisions.includes(revision)) revisions.push(revision);
}

/** Adds one weighted stack to a call tree keyed by the path of stable frame keys. */
function addStack(tree: Map<string, ProfileNode>, frames: readonly FrameDetail[], threadId: number, weight: number): void {
  let parent = "", depth = 0;
  for (const frame of frames) {
    const id = parent ? parent + ">" + frame.stableKey : frame.stableKey;
    let node = tree.get(id);
    if (!node) {
      node = {...frame, id, parentId: parent || null, depth, selfSamples: 0, totalSamples: 0, revisions: [], threadSamples: []};
      tree.set(id, node);
    }
    addNodeRevision(node, frame.revision);
    addThreadSamples(node, threadId, weight);
    node.totalSamples += weight;
    parent = id;
    depth++;
  }
  if (parent) tree.get(parent)!.selfSamples += weight;
}

// Toolbar.

function range(): {startMs: number; endMs: number} {
  return {startMs: Number(ui.startMs.value), endMs: Number(ui.endMs.value)};
}

/** The selected timeline range in ms from the start of the retained window, for exports. */
function selectedExportRange(): {startMs?: number; endMs?: number} {
  if (!selectedRange) return {};
  const bounds = timeBounds();
  return {startMs: (selectedRange[0] - bounds[0]) * 1000, endMs: (selectedRange[1] - bounds[0]) * 1000};
}

document.querySelectorAll<HTMLButtonElement>("[data-command]").forEach(button => {
  button.onclick = () => vscode.postMessage({
    type: "command",
    command: button.dataset.command as Extract<WebviewMessage, {type: "command"}>["command"],
    sampleRate: Number(ui.rate.value),
    allocationInterval: Number(ui.allocationInterval.value)
  });
});
document.querySelectorAll<HTMLButtonElement>("[data-export]").forEach(button => {
  button.onclick = () => vscode.postMessage({
    type: "exportCapture",
    format: button.dataset.export as Extract<WebviewMessage, {type: "exportCapture"}>["format"],
    ...selectedExportRange()
  });
});
ui.capture.onclick = () => vscode.postMessage({type: "capture"});
ui.openCapture.onclick = () => vscode.postMessage({type: "openCapture", ...range()});
ui.compareCapture.onclick = () => vscode.postMessage({type: "compareCapture", ...range()});
ui.revision.onchange = scheduleRender;
ui.mode.onchange = scheduleRender;
ui.thread.onchange = () => {
  invalidateRange();
  scheduleRender();
};

// Host messages.

window.addEventListener("message", (event: MessageEvent<HostMessage>) => {
  const data = event.data;
  switch (data.type) {
    case "error":
      ui.error.textContent = data.value;
      return;
    case "recording":
      ui.capture.textContent = data.active ? "Stop recording" : "Record";
      return;
    case "offline":
    case "comparison":
      loadCaptures(data.captures);
      return;
    case "connection":
      ui.connection.textContent = data.state + (data.delay ? " in " + data.delay + "ms" : "") + (data.gap ? " — sample gap after reconnect" : "");
      return;
    case "revision":
      markers.push(data.value);
      addRevision(data.value);
      break;
    case "snapshot":
      if (data.value) {
        applySnapshot(data.value);
        data.value.view?.revisionMarkers?.forEach(addRevision);
        addRevision(data.value);
      } else applySnapshot({});
      break;
  }
  scheduleRender();
});

function applySnapshot(snapshot: ProfilerSnapshot): void {
  const stream = snapshot.timeline;
  if ((snapshot.samples ?? 0) < samples) {
    // The runtime was reset: start over.
    nodes.clear();
    stackDefinitions.clear();
    markers.length = 0;
    resetTimeline();
  }
  samples = snapshot.samples ?? 0;
  if (nodes.size === 0 && snapshot.view?.flameGraph) {
    for (const node of snapshot.view.flameGraph) nodes.set(node.id, node);
    replaceAll(markers, snapshot.view.revisionMarkers ?? []);
  } else if (snapshot.viewDelta?.nodes) {
    for (const node of snapshot.viewDelta.nodes) nodes.set(node.id, node);
  }
  if (stream) {
    if (stream.reset) {
      timelineSamples = [];
      gcTimeline = [];
      allocationSamples = [];
      stackDefinitions.clear();
      if (stream.gap) ui.selection.textContent = "Timeline gap — retained window restarted";
    }
    for (const stack of stream.stacks ?? []) stackDefinitions.set(stack.key, stack.frameDetails);
    append(timelineSamples, stream.samples);
    append(gcTimeline, stream.counters);
    append(allocationSamples, stream.allocations);
    trim(timelineSamples, maxTimelineSamples);
    trim(allocationSamples, maxAllocationSamples);
    trim(gcTimeline, maxGcCounters);
  }
  invalidateRange();
  updateHealth(snapshot.viewDelta?.health ?? snapshot.view?.health);
}

/** Builds a call tree from one capture, or from two with per-node deltas (second minus first). */
function loadCaptures(captures: Capture[]): void {
  nodes.clear();
  stackDefinitions.clear();
  resetTimeline();
  samples = 0;
  const totals = new Map<string, {a: number; b: number; frames: string[]}>();
  captures.forEach((capture, index) => {
    for (const stack of capture.stacks) {
      if (!index) samples += stack.samples;
      const key = stack.frames.join(">");
      const total = totals.get(key) ?? {a: 0, b: 0, frames: stack.frames};
      if (index) total.b += stack.samples;
      else total.a += stack.samples;
      totals.set(key, total);
    }
  });
  totals.forEach(total => {
    let parent = "", depth = 0;
    for (const name of total.frames) {
      const id = parent ? parent + ">" + name : name;
      const node = nodes.get(id) ?? {id, parentId: parent || null, name, depth, selfSamples: 0, totalSamples: 0, delta: 0, revisions: []};
      node.totalSamples += total.a;
      node.delta = (node.delta ?? 0) + total.b - total.a;
      node.confidence = Math.abs(node.delta) / Math.sqrt(Math.max(1, total.a + total.b));
      nodes.set(id, node);
      parent = id;
      depth++;
    }
    if (parent) nodes.get(parent)!.selfSamples += total.a;
  });
  replaceAll(markers, (captures[0]?.timeline ?? []).filter(event => event.type === "metadata")
    .map((event, i) => ({moduleId: "capture", oldRevision: i, newRevision: i + 1, timestamp: event.ms})));
  ui.connection.textContent = captures.length === 2 ? "Offline comparison (|z| ≥ 1.96 is statistically notable)" : "Offline capture";
  scheduleRender();
}

function addRevision(marker: {newRevision?: number | null} | undefined): void {
  if (marker?.newRevision == null) return;
  const value = String(marker.newRevision);
  if (![...ui.revision.options].some(option => option.value === value)) ui.revision.add(new Option("Revision " + value, value));
}

function visible(node: ProfileNode): boolean {
  const revision = ui.revision.value, thread = ui.thread.value;
  return (revision === "all" || (node.revisions ?? []).includes(Number(revision)))
    && (thread === "all" || (node.threadSamples ?? []).some(t => t.threadId === Number(thread)));
}

function openSource(node: ProfileNode): void {
  if (node.file) vscode.postMessage({type: "openSource", file: node.file, line: node.line});
}

// Rendering.

function render(): void {
  const started = performance.now();
  if (rangeDirty) {
    rangeDirty = false;
    rebuildRange();
  }
  const allocationMode = ui.mode.value === "alloc";
  const source = allocationMode ? allocationNodes() : selectedRange ? filteredNodes : nodes;
  const all = [...source.values()];
  const values = all.filter(visible);
  const shownSamples = all.filter(n => n.depth === 0).reduce((sum, n) => sum + n.totalSamples, 0) || samples;

  const tree = document.createDocumentFragment();
  for (const node of values) {
    const row = document.createElement("div");
    const delta = node.delta ?? 0;
    row.className = "tree-row " + (delta > 0 ? "regression" : delta < 0 ? "improvement" : "");
    row.style.paddingLeft = node.depth * 16 + "px";
    row.textContent = node.name + "  " + formatMetric(node.selfSamples, allocationMode) + "/" + formatMetric(node.totalSamples, allocationMode) + (delta ? " Δ" + delta : "");
    row.title = (node.file ?? "") + (node.line ? ":" + node.line : "") + (delta ? " comparison delta " + delta : "");
    row.onclick = () => openSource(node);
    tree.appendChild(row);
  }
  ui.tree.replaceChildren(tree);

  const byDepth: ProfileNode[][] = [];
  for (const node of values) (byDepth[Math.max(0, Number(node.depth) || 0)] ??= []).push(node);
  const flame = document.createDocumentFragment();
  for (let depth = 0; depth < byDepth.length; depth++) {
    const row = document.createElement("div");
    row.className = "flame-row";
    for (const node of byDepth[depth] ?? []) {
      const box = document.createElement("div");
      box.className = "flame";
      box.style.width = Math.max(1, node.totalSamples * 100 / Math.max(1, shownSamples)) + "%";
      box.textContent = node.name + " " + formatMetric(node.totalSamples, allocationMode);
      box.onclick = () => openSource(node);
      row.appendChild(box);
    }
    flame.appendChild(row);
  }
  ui.flame.replaceChildren(flame);

  const markerList = document.createDocumentFragment();
  for (const marker of markers) {
    const row = document.createElement("div");
    row.className = "marker";
    row.textContent = "↻ module " + marker.moduleId + " revision " + marker.oldRevision + " → " + marker.newRevision;
    markerList.appendChild(row);
  }
  ui.markers.replaceChildren(markerList);

  renderTimeline();
  const latency = document.getElementById("uiLatency");
  if (latency) latency.textContent = "UI " + (performance.now() - started).toFixed(1) + " ms";
}

/** Call tree of sampled allocations weighted by bytes, within the selected range and thread. */
function allocationNodes(): Map<string, ProfileNode> {
  const result = new Map<string, ProfileNode>();
  const thread = ui.thread.value;
  for (const sample of allocationSamples) {
    if (selectedRange && (sample.timestamp < selectedRange[0] || sample.timestamp > selectedRange[1])) continue;
    if (thread !== "all" && sample.threadId !== Number(thread)) continue;
    addStack(result, sample.frameDetails ?? [], sample.threadId, Number(sample.allocated) * sample.interval);
  }
  return result;
}

function rebuildRange(): void {
  filteredNodes.clear();
  if (!selectedRange) return;
  const thread = ui.thread.value;
  for (const sample of timelineSamples) {
    if (sample.timestamp < selectedRange[0] || sample.timestamp > selectedRange[1]) continue;
    if (thread !== "all" && sample.threadId !== Number(thread)) continue;
    addStack(filteredNodes, stackDefinitions.get(sample.stackKey) ?? [], sample.threadId, 1);
  }
}

function formatMetric(value: number, bytes: boolean): string {
  return bytes ? formatBytes(value) : String(value);
}

function formatBytes(value: number | undefined): string {
  const n = Number(value ?? 0);
  if (n < 1024) return n + " B";
  if (n < 1048576) return (n / 1024).toFixed(1) + " KiB";
  return (n / 1048576).toFixed(1) + " MiB";
}

// Timeline.

ui.clearRange.onclick = () => {
  selectedRange = null;
  rangeDirty = false;
  filteredNodes.clear();
  ui.selection.textContent = rangeHint;
  scheduleRender();
};
ui.canvas.onpointerdown = event => {
  dragStart = event.offsetX;
  ui.canvas.setPointerCapture(event.pointerId);
};
ui.canvas.onpointerup = event => {
  if (dragStart == null || timelineSamples.length < 2) return;
  const bounds = timeBounds();
  const a = timeAt(Math.min(dragStart, event.offsetX), bounds), b = timeAt(Math.max(dragStart, event.offsetX), bounds);
  dragStart = null;
  if (b > a) {
    selectedRange = [a, b];
    ui.selection.textContent = ((a - bounds[0]) * 1000).toFixed(0) + "–" + ((b - bounds[0]) * 1000).toFixed(0) + " ms (" + ((b - a) * 1000).toFixed(0) + " ms)";
    rangeDirty = true;
    scheduleRender();
  }
};
window.addEventListener("resize", scheduleTimeline);

function timeBounds(): [number, number] {
  let min = Infinity, max = -Infinity;
  for (const sample of timelineSamples) {
    if (sample.timestamp < min) min = sample.timestamp;
    if (sample.timestamp > max) max = sample.timestamp;
  }
  for (const counter of gcTimeline) {
    if (counter.timestamp < min) min = counter.timestamp;
    if (counter.timestamp > max) max = counter.timestamp;
  }
  return min <= max ? [min, max] : [0, 1];
}

function timeAt(x: number, bounds: [number, number]): number {
  return bounds[0] + Math.max(0, Math.min(1, (x - plotLeft) / Math.max(1, ui.canvas.clientWidth - plotMargin))) * (bounds[1] - bounds[0]);
}

const tracks: {name: string; field: Exclude<keyof GcCounter, "timestamp">; rate?: boolean; color: string}[] = [
  {name: "heap", field: "heap", color: "#4ea1ff"},
  {name: "alloc/s", field: "allocated", rate: true, color: "#f0a33b"},
  {name: "collections", field: "collections", rate: true, color: "#55c271"},
  {name: "GC µs/s", field: "markMicros", rate: true, color: "#d66efd"}
];

function renderTimeline(): void {
  const canvas = ui.canvas;
  const dpr = devicePixelRatio || 1, w = canvas.clientWidth || 800, h = timelineHeight;
  if (canvas.width !== w * dpr || canvas.height !== h * dpr) {
    canvas.width = w * dpr;
    canvas.height = h * dpr;
  }
  const c = canvas.getContext("2d");
  if (!c) return;
  c.setTransform(dpr, 0, 0, dpr, 0, 0);
  c.clearRect(0, 0, w, h);
  const textColor = getComputedStyle(document.body).color;
  if (!timelineSamples.length && !gcTimeline.length) {
    c.fillStyle = textColor;
    c.fillText("Waiting for telemetry…", 12, 24);
    return;
  }
  const b = timeBounds();
  const x = (t: number) => plotLeft + (t - b[0]) / Math.max(0.000001, b[1] - b[0]) * (w - plotMargin);
  tracks.forEach((track, i) => {
    const top = 6 + i * 52, bottom = top + 39;
    const values = gcTimeline.map((g, j) => {
      if (!track.rate) return Number(g[track.field]) || 0;
      if (!j) return 0;
      const previous = gcTimeline[j - 1];
      return Math.max(0, (Number(g[track.field]) - Number(previous[track.field])) / Math.max(0.001, g.timestamp - previous.timestamp));
    });
    let max = 1;
    for (const value of values) if (value > max) max = value;
    c.fillStyle = textColor;
    c.fillText(track.name, 4, top + 12);
    c.strokeStyle = track.color;
    c.beginPath();
    gcTimeline.forEach((g, j) => {
      const px = x(g.timestamp), py = bottom - values[j] / max * 31;
      if (j) c.lineTo(px, py);
      else c.moveTo(px, py);
    });
    c.stroke();
  });
  if (selectedRange) {
    c.fillStyle = "rgba(100,150,255,.18)";
    c.fillRect(x(selectedRange[0]), 0, x(selectedRange[1]) - x(selectedRange[0]), h);
  }
  c.fillStyle = textColor;
  c.fillText("0 ms", plotLeft, h - 4);
  c.fillText(Math.round((b[1] - b[0]) * 1000) + " ms", Math.max(60, w - 65), h - 4);
}

// Health bar.

function updateHealth(health: ProfilerHealth | undefined): void {
  if (!health) return;
  const gc = (health.gcStats ?? []).at(-1);
  const items = [
    "buffer " + Math.round((Number(health.bufferUtilization) || 0) * 100) + "%",
    "rate " + health.requestedSampleRate + " Hz",
    "stalls " + health.stalls,
    "GC samples " + (health.gcSamples ?? 0)
  ];
  if (gc) items.push("heap " + formatBytes(gc.heap), "allocated " + formatBytes(gc.allocated), "collections " + gc.collections);
  items.push(
    "native symbols " + (health.nativeSymbolCount ?? 0),
    "generated " + (health.generatedBytes ?? 0) + " B",
    "sent " + (health.sentBytes ?? 0) + " B",
    "metadata " + Number(health.metadataRefreshMs ?? 0).toFixed(1) + " ms"
  );
  const spans = items.map(text => {
    const span = document.createElement("span");
    span.textContent = text;
    return span;
  });
  const latency = document.createElement("span");
  latency.id = "uiLatency";
  latency.textContent = "UI — ms";
  ui.health.replaceChildren(...spans, latency);

  const select = ui.thread, selected = select.value;
  for (const thread of health.threads ?? []) {
    const value = String(thread.id);
    if (![...select.options].some(option => option.value === value)) select.add(new Option(thread.name, value));
  }
  select.value = [...select.options].some(option => option.value === selected) ? selected : "all";
}

scheduleRender();
