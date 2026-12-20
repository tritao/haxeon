package state;

import haxeon.ui.core.UiInspector.UiNodeSnapshot;
import haxeon.ui.semantics.AccessibilityAudit.AccessibilityIssue;

/**
 * What the explorer shows of its own frames, as it shows it: captions' text and, while the inspector is open, the node it
 * shows with its ancestors and first children (`records`, with style details) and the tree's accessibility audit. A build reads these, never the frames themselves: the explorer samples them after
 * every frame (UiExplorer.sampleLiveReadings), writing a reading only when it changed, so a kept build and a fresh one show
 * the same and the readings settle once the frames do.
 */
class LiveReadings implements Observable {
	/** The live viewport card's description: the last frame's nodes. */
	public var frameNodes:String = "";

	/** A frame's submit work and the raster cache counters: what showing them changes, so refreshed every few frames. */
	public var submitWork:String = "";

	public var rasterCache:String = "";

	/** The inspector's frame metrics, refreshed with the two above. */
	public var frameMetrics:String = "";

	/**
	 * The rendering page's workload tiles: the last frame's retained nodes, and, refreshed with the readings above, its
	 * paint work and the raster cache.
	 */
	public var workloadNodes:String = "";

	public var workloadPaint:String = "";

	public var workloadCache:String = "";

	/** The focused text editor's diagnostics, and the platform's text input. */
	public var textDiagnostics:String = "";

	public var textInputStatus:String = "";

	public var records:Array<UiNodeSnapshot> = [];
	public var issues:Array<AccessibilityIssue> = [];

	/** The node the inspector shows, of `records`; 0 for none. */
	public var inspectedId:Int = 0;

	public function new() {}
}
