package state;

import haxeon.ui.Renderer.RendererStats;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.UiInspector.UiNodeSnapshot;
import haxeon.ui.semantics.AccessibilityAudit.AccessibilityIssue;
import haxeon.ui.widgets.text.TextEditorState.TextEditorDiagnostics;

/**
 * What the explorer shows of its own frames: their metrics, the renderer's counters and, while the inspector is open, a
 * snapshot of the tree and its accessibility audit. A build reads these, never the frames themselves: the explorer samples
 * them after a frame (UiExplorer.sampleLiveReadings), so a kept build and a fresh one show the same, and showing a reading
 * does not make the next one. That includes the focused text editor's diagnostics, which it publishes as it is laid out.
 */
class LiveReadings implements Observable {
	public var metrics:Null<UiFrameMetrics> = null;
	public var rendererStats:Null<RendererStats> = null;
	public var records:Array<UiNodeSnapshot> = [];
	public var issues:Array<AccessibilityIssue> = [];

	/** The node the inspector shows, with its style details, while its style tab is open. */
	public var inspectedNode:Null<UiNodeSnapshot> = null;
	public var textDiagnostics:Null<TextEditorDiagnostics> = null;

	/** Whether the platform's text input was asked about, and whether it composes text (an IME). */
	public var textInputChecked:Bool = false;

	public var textInputSupported:Bool = false;

	public function new() {}
}
