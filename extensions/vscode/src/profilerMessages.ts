// Messages between the profiler panel (extension host) and its webview.
// Types only: this file is checked by both the host and the webview builds, so it must not use Node or DOM APIs.

export interface ThreadSamples {
  threadId: number;
  samples: number;
}

/** One frame of a sampled stack, as the runtime describes it. */
export interface FrameDetail {
  stableKey: string;
  name: string;
  file?: string;
  line?: number;
  revision?: number | null;
}

/** A call-tree node: one path from a root frame. */
export interface ProfileNode {
  id: string;
  parentId: string | null;
  name: string;
  depth: number;
  selfSamples: number;
  totalSamples: number;
  delta?: number;
  confidence?: number;
  revisions?: number[];
  threadSamples?: ThreadSamples[];
  file?: string;
  line?: number;
}

export interface RevisionMarker {
  moduleId: string;
  oldRevision: number;
  newRevision: number;
  timestamp?: number;
}

export interface TimelineSample {
  timestamp: number;
  threadId: number;
  stackKey: string;
}

export interface GcCounter {
  timestamp: number;
  heap: number;
  allocated: number;
  collections: number;
  markMicros: number;
}

export interface AllocationSample {
  timestamp: number;
  threadId: number;
  /** Bytes of the sampled allocation; may arrive as a string for 64-bit values. */
  allocated: number | string;
  interval: number;
  frameDetails?: FrameDetail[];
}

export interface StackDefinition {
  key: string;
  frameDetails: FrameDetail[];
}

export interface TimelineStream {
  reset?: boolean;
  gap?: boolean;
  stacks?: StackDefinition[];
  samples?: TimelineSample[];
  counters?: GcCounter[];
  allocations?: AllocationSample[];
}

export interface GcStat {
  heap: number;
  allocated: number;
  collections: number;
}

export interface ProfilerHealth {
  bufferUtilization?: number;
  requestedSampleRate?: number;
  stalls?: number;
  gcSamples?: number;
  gcStats?: GcStat[];
  nativeSymbolCount?: number;
  generatedBytes?: number;
  sentBytes?: number;
  metadataRefreshMs?: number;
  threads?: {id: number; name: string}[];
}

/** A live profiler snapshot from the language server. The first carries `view`, later ones `viewDelta`. */
export interface ProfilerSnapshot {
  state?: string;
  error?: string;
  samples?: number;
  newRevision?: number | null;
  timeline?: TimelineStream;
  view?: {flameGraph?: ProfileNode[]; revisionMarkers?: RevisionMarker[]; health?: ProfilerHealth};
  viewDelta?: {nodes?: ProfileNode[]; health?: ProfilerHealth};
}

export type CaptureEvent =
  | {type: "metadata"; ms: number}
  | {type: "samples"; ms: number; bytes: number};

/** An offline .hlpc capture: folded stacks plus the record timeline. */
export interface Capture {
  path: string;
  stacks: {frames: string[]; samples: number}[];
  timeline: CaptureEvent[];
}

export type ConnectionState = "connected" | "reconnecting" | "reconnected";

export type HostMessage =
  | {type: "snapshot"; value: ProfilerSnapshot | null | undefined}
  | {type: "revision"; value: RevisionMarker}
  | {type: "connection"; state: ConnectionState; delay?: number; gap?: boolean}
  | {type: "recording"; active: boolean}
  | {type: "offline" | "comparison"; captures: Capture[]}
  | {type: "error"; value: string};

export type ProfilerCommand = "connect" | "start" | "pause" | "reset" | "disconnect";

export type ExportFormat = "folded" | "perfetto";

export interface TimeRange {
  startMs?: number;
  endMs?: number;
}

export type WebviewMessage =
  | {type: "command"; command: ProfilerCommand; sampleRate: number; allocationInterval: number}
  | {type: "capture"}
  | ({type: "openCapture" | "compareCapture"} & TimeRange)
  | ({type: "exportCapture"; format: ExportFormat} & TimeRange)
  | {type: "openSource"; file: string; line?: number};
