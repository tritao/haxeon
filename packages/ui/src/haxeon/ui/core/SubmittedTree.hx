package haxeon.ui.core;

import haxeon.ui.IntNodeMap;
import haxeon.ui.semantics.AccessibilityProjection;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.theme.Theme;

/**
 * What a UiContext keeps for the tree it submitted last, and only as long as that tree: `UiContext.releaseRetained`
 * replaces it whole, so nothing here outlives the tree it was kept for. State that reaches the tree's nodes, its views
 * or their handlers belongs here; a live patch that removes code is refused while a closure from the old tree is
 * still reachable.
 */
internal class SubmittedTree {
	/** The render tree of the last frame built, or null before the first. */
	public var root:Null<RenderNode> = null;

	/** The root whose shape and index the comparison keeps; a frame that kept it compares what it touched. */
	public var keptRoot:Null<RenderNode> = null;

	/** The root `submit` was last given, which the next one is compared with when it is a component. */
	public var view:Null<View> = null;

	/**
	 * Whether the submitted frame is what `submit` built for `view`, so a component root equal to it may reuse or patch
	 * that frame. Anything else that replaces the tree clears it.
	 */
	public var forRoot:Bool = false;

	/** What the frame was built from: a frame may be reused only while each still matches. */
	public var interactionRevision:Int = -1;

	public var retainedEditRevision:Int = 0;
	public var layoutRequestRevision:Int = 0;
	public var bindingRequestRevision:Int = 0;
	public var styleRevision:Int = -1;
	public var gestureRevision:Int = -1;
	public var nodeCount:Int = 0;
	public var frameWidth:Float = -1.0;
	public var frameHeight:Float = -1.0;
	public var theme:Null<Theme> = null;
	public var styleSheet:Null<StyleSheet> = null;

	/** The tree's nodes by widget ID. */
	public final nodesById:IntNodeMap<RenderNode> = new IntNodeMap(256);

	/** The mounted nodes with geometry callbacks, and those painted by Haxe, in tree order. */
	public final geometryNodes:Array<RenderNode> = [];

	public final paintNodes:Array<RenderNode> = [];

	/** Nodes with painters whose interaction state changed, invalidated after the frame's comparison. */
	public final interactionPaintNodes:Array<RenderNode> = [];

	/** The last hit-test path, reused while all of its nodes are still the tree's: the dispatcher treats paths as immutable. */
	public var hitPath:Null<Array<RenderNode>> = null;

	/** The node the inspection overlay highlights. */
	public var inspectionNode:Null<RenderNode> = null;

	/**
	 * The accessibility tree, kept while a surface shows it or retention verification checks it (ADR 0011, section 5),
	 * and changed where frames change it.
	 */
	public var accessibility:Null<AccessibilityProjection> = null;

	/** Fingerprints of the tree's nodes by widget ID, while verification is on. */
	public final fingerprints:Map<Int, Int> = new Map();

	/** Every node and its fingerprint, while verify mode checks geometry callbacks. */
	public final callbackNodes:Array<RenderNode> = [];

	public final callbackFingerprints:Array<Int> = [];

	public function new() {}
}
