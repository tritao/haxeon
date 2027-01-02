package haxeon.ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.core.RenderNode;
import nativekit.ffi.NativeKitCanvas.CanvasTextPaintFlag;
import nativekit.ffi.NativeKitUI;
import nativekit.ffi.NativeKitUI.NativeKitUIConstants;
import nativekit.ffi.NativeKitUI.NkuiLayoutClipFlags;
import nativekit.ffi.NativeKitUI.NkuiLayoutNodeFlags;
import nativekit.ffi.NativeKitUI.UiLayoutSceneKind;
import nativekit.ffi.NativeKitUI.UiLayoutTextRunKind;
import runtime.memory.NativeSpan;
import runtime.memory.RawPtr;

/** `nkui_layout_scene_header`: the start of a layout session's scene store. */
internal struct LayoutSceneHeader {
	public var version:Int;
	public var nodeCapacity:Int;
	public var nodesOffset:Int;
	public var wordCapacity:Int;
	public var wordsOffset:Int;
	public var textCapacity:Int;
	public var textOffset:Int;
	public var kind:Int;
	public var nodeCount:Int;
	public var removedCount:Int;
	public var childWords:Int;
	public var finalCount:Int;
	public var textBytes:Int;
	public var runCapacity:Int;
	public var runsOffset:Int;
	public var runWords:Int;
}

/** `nkcanvas_color`, as a scene record holds it. */
internal struct LayoutSceneColor {
	public var red:Float32;
	public var green:Float32;
	public var blue:Float32;
	public var alpha:Float32;
}

/** `nkui_layout_scene_transform`. */
internal struct LayoutSceneTransform {
	public var a:Float32;
	public var b:Float32;
	public var c:Float32;
	public var d:Float32;
	public var tx:Float32;
	public var ty:Float32;
}

/** `nkui_layout_scene_node`: one node's record in the scene store, which `nativekit_ui_layout.h` documents field by field. */
internal struct LayoutSceneNode {
	public var id:Int;
	public var parent:Int;
	public var visualKind:Int;
	public var flags:Int;
	public var clipFlags:Int;
	public var x:Float32;
	public var y:Float32;
	public var width:Float32;
	public var height:Float32;
	public var textX:Float32;
	public var textY:Float32;
	public var textWidth:Float32;
	public var baseline:Float32;
	public var scrollX:Float32;
	public var scrollY:Float32;
	public var background:LayoutSceneColor;
	public var radiusTopLeft:Float32;
	public var radiusTopRight:Float32;
	public var radiusBottomLeft:Float32;
	public var radiusBottomRight:Float32;
	public var borderColor:LayoutSceneColor;
	public var borderWidth:Float32;
	public var shadowColor:LayoutSceneColor;
	public var shadowOffsetX:Float32;
	public var shadowOffsetY:Float32;
	public var shadowBlurSigma:Float32;
	public var shadowSpread:Float32;
	public var textOffset:Int;
	public var textLength:Int;
	public var textColor:LayoutSceneColor;
	public var fontFamily:Int;
	public var fontSize:Float32;
	public var letterSpacing:Float32;
	public var fontWeight:Int;
	public var fontStyle:Int;
	public var lineHeight:Float32;
	public var textWrap:Int;
	public var textAlignment:Int;
	public var textDirection:Int;
	public var tabWidth:Int;
	public var transform:LayoutSceneTransform;
	public var transformOriginX:Float32;
	public var transformOriginY:Float32;
	public var zIndex:Int;
	public var contentRevision:Int;
	public var geometryRevision:Int;
	public var compositeRevision:Int;
	public var paintRank:Int;
	public var paintKey:Int;
	public var anchor:Int;
	public var placed:LayoutSceneTransform;
	public var clipSource:Int;
	public var runOffset:Int;
	public var shapingStyleCount:Int;
	public var shapingRunCount:Int;
	public var paintRunCount:Int;
}

/** `nkui_layout_text_shaping_style`: a distinct style of a record's shaping runs, in its run table. */
internal struct LayoutTextShapingStyle {
	public var fontFamily:Int;
	public var fontSize:Float32;
	public var letterSpacing:Float32;
	public var fontWeight:Int;
	public var fontStyle:Int;
	public var objectWidth:Float32;
	public var objectHeight:Float32;
}

/** `nkui_layout_text_run`: a shaping run of a record's text, in its run table. */
internal struct LayoutTextRun {
	public var start:Int;
	public var end:Int;
	public var kind:Int;
	public var style:Int;
}

/** `nkui_layout_text_paint_run`: a paint run of a record's text, in its run table, its colours 8-bit RGBA. */
internal struct LayoutTextPaintRun {
	public var start:Int;
	public var end:Int;
	public var flags:Int;
	public var color:Int;
	public var decorationColor:Int;
	public var markColor:Int;
}

/**
 * A layout session's scene store: native memory the session owns (`nkui_layout_session_scene`), which a transaction
 * writes its records, words and text into in place, and native code reads there when the scene is committed. Nothing
 * is encoded on the way or parsed on arrival. Each region is a span as long as its capacity, so every write into one
 * is checked against it. The spans are valid until the store grows, which only `reserve` asks for; it finds them
 * again after.
 */
internal class LayoutSceneStore {
	public private(set) var header:RawPtr<LayoutSceneHeader>;
	public private(set) var nodes:NativeSpan<LayoutSceneNode>;
	public private(set) var words:NativeSpan<Int>;
	public private(set) var text:NativeSpan<UInt8>;
	/** The records' run tables (`nkui_layout_text_shaping_style`, `nkui_layout_text_run`, `nkui_layout_text_paint_run`). */
	public private(set) var runs:NativeSpan<Int>;

	public function new(final session:nkui_layout_session) {
		// The records are written field by field from these declarations, so they must be the C ones.
		if (sizeof<LayoutSceneHeader>() != nkui_layout_scene_header.byteSize()
			|| sizeof<LayoutSceneNode>() != nkui_layout_scene_node.byteSize()
			|| offsetof<LayoutSceneNode>("transform") != 208 || offsetof<LayoutSceneNode>("clipSource") != 292
			|| offsetof<LayoutSceneNode>("runOffset") != 296
			|| nkui_layout_text_shaping_style.byteSize() != ShapingStyleWords * 4
			|| nkui_layout_text_run.byteSize() != ShapingRunWords * 4
			|| nkui_layout_text_paint_run.byteSize() != PaintRunWords * 4
			|| sizeof<LayoutTextShapingStyle>() != ShapingStyleWords * 4
			|| sizeof<LayoutTextRun>() != ShapingRunWords * 4
			|| sizeof<LayoutTextPaintRun>() != PaintRunWords * 4) {
			throw Exception("The scene store's records do not match nativekit_ui_layout.h");
		}
		header = RawPtr.nullPtr();
		unsafe {
			nodes = NativeSpan<LayoutSceneNode>(RawPtr.nullPtr(), 0);
			words = NativeSpan<Int>(RawPtr.nullPtr(), 0);
			text = NativeSpan<UInt8>(RawPtr.nullPtr(), 0);
			runs = NativeSpan<Int>(RawPtr.nullPtr(), 0);
		}
		locate();
	}

	/** The words of a run table's entries. */
	public static inline final ShapingStyleWords = 7;
	public static inline final ShapingRunWords = 4;
	public static inline final PaintRunWords = 6;

	/**
	 * Makes the store hold at least `nodes` records, `words` words, `textBytes` bytes of text and `runWords` words of run
	 * tables, keeping its contents.
	 */
	public function reserve(nodes:Int, words:Int, textBytes:Int, runWords:Int):Void {
		if (nodes <= this.nodes.length() && words <= this.words.length() && textBytes <= text.length()
			&& runWords <= runs.length()) {
			return;
		}
		UiResult.check(NativeKitUI.nkui_layout_session_reserve_scene(session, nodes, words, textBytes, runWords),
			"layoutSession.reserveScene");
		locate();
	}

	/** Takes the store's address and regions from native, checking that the regions lie inside it. */
	function locate():Void {
		var store = NativeKitUI.nkui_layout_session_scene(session);
		var bytes = store.length() * 4;
		if (bytes < sizeof<LayoutSceneHeader>()) throw Exception("The layout session has no scene store");
		unsafe {
			var base = store.data();
			header = base.castTo();
			var at = header.ref;
			if (at.version != NativeKitUIConstants.NKUI_LAYOUT_SCENE_VERSION
				|| !inside(at.nodesOffset, at.nodeCapacity, sizeof<LayoutSceneNode>(), bytes)
				|| !inside(at.wordsOffset, at.wordCapacity, 4, bytes)
				|| !inside(at.textOffset, at.textCapacity, 1, bytes)
				|| !inside(at.runsOffset, at.runCapacity, 4, bytes)) {
				throw Exception("The layout session's scene store is not one this framework writes");
			}
			// The session owns the memory, and lets go of this store when it frees it, so the spans have no owner to ask.
			nodes = NativeSpan<LayoutSceneNode>(base.byteOffset(at.nodesOffset).castTo(), at.nodeCapacity);
			words = NativeSpan<Int>(base.byteOffset(at.wordsOffset).castTo(), at.wordCapacity);
			text = NativeSpan<UInt8>(base.byteOffset(at.textOffset).castTo(), at.textCapacity);
			runs = NativeSpan<Int>(base.byteOffset(at.runsOffset).castTo(), at.runCapacity);
		}
	}

	static function inside(offset:Int, count:Int, size:Int, bytes:Int):Bool
		return offset >= sizeof<LayoutSceneHeader>() && count >= 0 && offset <= bytes
			&& count <= Math.trunc((bytes - offset) / size);
}

/**
 * Writes a retained Haxe node tree into a layout session's scene store: the whole tree, or a patch of what changed since
 * the last commit. A patch costs what changed (ADR 0011, section 6): it descends the nodes' marks, writing the records
 * of the nodes marked changed and of new subtrees and the child lists of the parents marked so, and finds the nodes
 * that left through those parents' removal records and the nodes they replaced. Each record and its text go into the
 * store as the walk meets its node, with nothing staged between.
 */
internal class LayoutTransaction {
	/** The nodes of the records written, in order, which `commit` notes as submitted. */
	final nodes:Array<RenderNode> = [];
	/** The store the walk writes into, and how much of its text the records written so far take; null only for `check`. */
	var store:Null<LayoutSceneStore> = null;
	var textUsed:Int = 0;
	/** How much of its run region the records written so far take. */
	var runsUsed:Int = 0;
	/** Identifies the current encode; a node stamped with it has already been appended, so it is duplicated or cyclic. */
	static var encodeCounter:Int = 0;
	var encodeStamp:Int = 0;
	var nodeCount:Int = 0;
	var lastParentCount:Int = 0;
	final removedIds:Array<Int> = [];
	/**
	 * The submitted nodes whose records NativeKit no longer holds once the patch is committed: those whose IDs it removes,
	 * and those whose IDs another node admitted in their place now has.
	 */
	final unsubmitted:Array<RenderNode> = [];
	/** The parents whose child lists the payload carries. */
	final changedParents:Array<RenderNode> = [];
	/** Of those, the ones in the tree before, whose removal records and replaced nodes name what left. */
	final keptParents:Array<RenderNode> = [];
	var treeCount:Int = 0;
	var patch:Bool = false;
	var rootChanged:Bool = false;
	var captureContentVersions:Bool = true;
	/** The solver whose output `writeInto` is writing. */
	var solver:Null<haxeon.ui.layout.LayoutSolver> = null;

	/**
	 * The submitted tree, as the last commit left it: its nodes are those carrying `generation`
	 * (`RenderNode.submittedGeneration`), and here are its root and its node count. A full commit starts a new
	 * generation, so nodes of a tree submitted before are not taken for submitted after. Generations are unique across
	 * transactions, so a transaction never takes another's nodes for its own.
	 */
	static var generations:Int = 0;
	var generation:Int = ++generations;
	var submittedRoot:Int = 0;
	var submittedRootNode:Null<RenderNode> = null;
	var submittedCount:Int = 0;
	/** The replacements this patch met, which take their predecessors' places as submitted on commit. */
	final replacements:Array<RenderNode> = [];
	/** Whether the last encode was a full one, and its root. */
	var encodedFull:Bool = false;
	var encodedRoot:Null<RenderNode> = null;
	/** This encode's IDs: those in the tree (full), or met under a changed parent or added (patch). */
	final treeIndex:IntIndex = IntIndex();
	final addedIds:IntIndex = IntIndex();
	final removedSet:IntIndex = IntIndex();
	var addedCount:Int = 0;
	final intrinsicNodes:Array<RenderNode> = [];

	public function updatedCount():Int return nodeCount;
	public function removedCount():Int return removedIds.length;
	public function parentCount():Int return changedParents.length > 0 ? changedParents.length : lastParentCount;

	/** Acknowledge only a successful native submit; encoding or a failed submit does not advance the base. */
	public function commit():Void {
		if (encodedFull) {
			generation = ++generations;
		}
		else {
			for (node in unsubmitted) node.submittedGeneration = 0;
			for (node in replacements) {
				var previous = node.replaced;
				if (previous != null && previous.submittedGeneration == generation) previous.submittedGeneration = 0;
			}
		}
		for (index in 0...nodeCount) nodes[index].submittedGeneration = generation;
		for (node in replacements) {
			node.submittedGeneration = generation;
			node.replaced = null;
		}
		lastParentCount = changedParents.length;
		unsubmitted.truncate(0);
		replacements.truncate(0);
		nodes.truncate(0);
		changedParents.truncate(0);
		keptParents.truncate(0);
		var root = encodedRoot;
		encodedRoot = null;
		submittedRootNode = root;
		submittedRoot = root == null ? 0 : root.nodeId;
		submittedCount = treeCount;
	}

	/**
	 * The node whose record NativeKit holds for `node`'s ID, as this transaction's commits sent it, when that is `node`
	 * or the node it replaced; else null. Another object of a submitted node's ID, built without adopting it, is not
	 * taken for it: it is admitted as new, and found to have taken the submitted node's place when that node leaves.
	 */
	function submittedOf(node:RenderNode):Null<RenderNode> {
		if (node.submittedGeneration == generation) return node;
		var previous = node.replaced;
		return previous != null && previous.submittedGeneration == generation ? previous : null;
	}

	inline function known(node:RenderNode):Bool
		return submittedOf(node) != null;

	public function new() {}

	/** The nodes of the last written tree that carry intrinsic content. */
	public function nodesWithIntrinsicContent():Array<RenderNode>
		return intrinsicNodes;

	/** Throws for what writing `root`'s whole tree would reject, without a session to write it into. */
	@:allow(LayoutSessionSmoke)
	public static function check(root:RenderNode):Void {
		LayoutTransaction().collect(null, root, false, false, null);
	}

	/**
	 * Writes `root`'s tree into `store`, as `layout` (the solver that laid it out) placed it: with `retain`, what the
	 * nodes' marks show changed since the last commit; whole without it, or when nothing was committed.
	 */
	public function writeInto(store:LayoutSceneStore, root:RenderNode, layout:haxeon.ui.layout.LayoutSolver,
			retain:Bool = false, captureContentVersions:Bool = true):Void {
		collect(store, root, retain, captureContentVersions, layout);
		var childWords = 0;
		if (patch) {
			childWords = rootChanged ? 3 : 0;
			for (parent in changedParents) childWords += 2 + parent.children.length;
			store.reserve(nodeCount, removedIds.length + childWords, textUsed, runsUsed);
			var words = unsafe {
				store.words.asSpan()
			}, cursor = 0;
			for (id in removedIds) words.set(cursor++, id);
			if (rootChanged) {
				words.set(cursor++, 0);
				words.set(cursor++, 1);
				words.set(cursor++, root.nodeId);
			}
			for (parent in changedParents) {
				words.set(cursor++, parent.nodeId);
				words.set(cursor++, parent.children.length);
				for (child in parent.children) words.set(cursor++, child.nodeId);
			}
		}
		var header = store.header;
		unsafe {
			header.ref.kind = patch ? UiLayoutSceneKind.Patch.rawValue
				: UiLayoutSceneKind.Full.rawValue;
			header.ref.nodeCount = nodeCount;
			header.ref.removedCount = patch ? removedIds.length : 0;
			header.ref.childWords = childWords;
			header.ref.finalCount = patch ? treeCount : 0;
			header.ref.textBytes = textUsed;
			header.ref.runWords = runsUsed;
		}
	}

	/**
	 * Walks what `writeInto` writes, writing each record into `store` as it meets its node: a patch also notes its
	 * removals and the parents whose child lists it carries. Without a store it only checks the records.
	 */
	function collect(store:Null<LayoutSceneStore>, root:RenderNode, retain:Bool, captureContentVersions:Bool,
			layout:Null<haxeon.ui.layout.LayoutSolver>):Void {
		if (root == null)
			throw Exception("Layout transaction requires a root node");

		nodeCount = 0;
		treeCount = 0;
		textUsed = 0;
		runsUsed = 0;
		treeIndex.clear();
		removedIds.truncate(0);
		unsubmitted.truncate(0);
		replacements.truncate(0);
		changedParents.truncate(0);
		keptParents.truncate(0);
		intrinsicNodes.truncate(0);
		this.captureContentVersions = captureContentVersions;
		patch = retain && layout != null && submittedRoot != 0;
		rootChanged = patch && submittedRoot != root.nodeId;
		encodeStamp = ++encodeCounter;
		encodedRoot = root;
		encodedFull = !patch;
		this.store = store;
		solver = layout;
		if (patch && layout != null) encodePatch(root, layout);
		else appendNode(root, -1);
		this.store = null;
		solver = null;
		nodes.truncate(nodeCount);
	}

	/** Throws when `node` holds a value its record cannot carry. */
	static function validate(node:RenderNode):Void {
		var style = node.storedStyle;
		var nodeTextStyle = node.peekTextStyle(), nodeParagraphStyle = node.peekParagraphStyle();
		var lineHeight:Float = nodeParagraphStyle.lineHeight ?? 0.0;
		if (node.nodeId <= 0 || node.nodeId == 0x80000000)
			throw Exception("Layout node ID is out of range");
		if (node.measureVersion < 0 || node.contentRevision < 0 || node.geometryRevision < 0
			|| node.compositeRevision < 0) {
			throw Exception("Layout revisions must be non-negative");
		}
		if (!finitePositive(nodeTextStyle.fontSize) || !finite(nodeTextStyle.letterSpacing) || !finite(lineHeight)
			|| lineHeight < 0.0) {
			throw Exception("Layout text style values are invalid");
		}
		if (!finite(style.transformOriginX) || style.transformOriginX < 0.0 || style.transformOriginX > 1.0
			|| !finite(style.transformOriginY) || style.transformOriginY < 0.0 || style.transformOriginY > 1.0) {
			throw Exception("Layout transform origin must be normalized");
		}
		if (!validAxis(style.width) || !validAxis(style.height) || !finite(style.aspectRatio)
			|| style.aspectRatio < 0.0) {
			throw Exception("Layout sizing values are invalid: node=" + node.nodeId + ", width="
				+ axisDescription(style.width)
				+ ", height=" + axisDescription(style.height) + ", aspect=" + style.aspectRatio);
		}
		var positioning = style.positioning;
		if (!validSpacing(style.padding.left) || !validSpacing(style.padding.right)
			|| !validSpacing(style.padding.top) || !validSpacing(style.padding.bottom)
			|| !validSpacing(style.childGap) || !validSpacing(style.rowGap) || !validSpacing(style.columnGap)
			|| !finite(style.positionX) || !finite(style.positionY) || style.zIndex < -32768
			|| style.zIndex > 32767) {
			throw Exception("Layout alignment or positioning is invalid");
		}
		if (node.anchor != null && positioning != LayoutPositioning.Absolute)
			throw Exception("A layout anchor requires absolute positioning");
		if (nodeParagraphStyle.tabWidth < 0) throw Exception("Tab width cannot be negative");
		var runs = node.textRuns;
		if (runs != null) {
			var count = node.text == null ? 0 : node.text.codePointCount();
			var shapingEnd = runs.shapingEnd();
			if (shapingEnd >= 0 && shapingEnd != count)
				throw Exception("A text node's shaping runs must cover its text");
			if (runs.paint.length > 0 && runs.paint[runs.paint.length - 1].end > count)
				throw Exception("A text node's paint runs must lie within its text");
		}
		var transform = style.transform;
		var determinant = transform.a * transform.d - transform.b * transform.c;
		if (!finite(transform.a) || !finite(transform.b) || !finite(transform.c) || !finite(transform.d)
			|| !finite(transform.tx) || !finite(transform.ty) || (determinant > -0.000001 && determinant < 0.000001)) {
			throw Exception("Layout transform must be finite and invertible");
		}
		if (style.overlay && positioning != LayoutPositioning.Absolute)
			throw Exception("Layout overlays require absolute positioning");
	}

	/** The record flags `node`'s own inputs set; its placement adds the rest. */
	public static function inputFlags(node:RenderNode):Int {
		var style = node.storedStyle;
		var flags = style.visible ? NkuiLayoutNodeFlags.Visible.rawValue : 0;
		if (style.overlay) flags |= NkuiLayoutNodeFlags.Overlay.rawValue;
		if (node.scroll != null) flags |= NkuiLayoutNodeFlags.Scrolls.rawValue;
		if (style.positioning == LayoutPositioning.Absolute) {
			flags |= NkuiLayoutNodeFlags.Floating.rawValue;
			if (style.clipToParent) flags |= NkuiLayoutNodeFlags.ClipToParent.rawValue;
		}
		return flags;
	}

	/** Writes `node`'s record, its text already at `textOffset` in the store's text. */
	static unsafe function writeRecord(record:RawPtr<LayoutSceneNode>, node:RenderNode, parent:Int, textOffset:Int,
			textLength:Int, layout:haxeon.ui.layout.LayoutSolver):Void {
		var style = node.storedStyle;
		var nodeTextStyle = node.peekTextStyle(), nodeParagraphStyle = node.peekParagraphStyle();
		record.ref.id = node.nodeId;
		record.ref.parent = parent;
		record.ref.visualKind = node.visualKind.rawValue;
		record.ref.flags = inputFlags(node) | layout.writePlacement(node.nodeId, record);
		var clip = (style.clipHorizontal ? NkuiLayoutClipFlags.Horizontal : NkuiLayoutClipFlags.empty())
			| (style.clipVertical ? NkuiLayoutClipFlags.Vertical : NkuiLayoutClipFlags.empty());
		record.ref.clipFlags = clip.rawValue;
		var background = style.background;
		record.ref.background.red = cast background.red;
		record.ref.background.green = cast background.green;
		record.ref.background.blue = cast background.blue;
		record.ref.background.alpha = cast background.alpha;
		record.ref.radiusTopLeft = cast style.radius.topLeft;
		record.ref.radiusTopRight = cast style.radius.topRight;
		record.ref.radiusBottomLeft = cast style.radius.bottomLeft;
		record.ref.radiusBottomRight = cast style.radius.bottomRight;
		var computed = node.computedStyle;
		if (computed != null && node.hasStyleBorder()) {
			var border = computed.getColor(haxeon.ui.style.StyleProperty.BorderColor);
			var borderW:Float = computed.getNumber(haxeon.ui.style.StyleProperty.BorderWidth);
			record.ref.borderColor.red = cast border.red;
			record.ref.borderColor.green = cast border.green;
			record.ref.borderColor.blue = cast border.blue;
			record.ref.borderColor.alpha = cast border.alpha;
			record.ref.borderWidth = cast borderW;
		} else {
			record.ref.borderColor.red = 0.0;
			record.ref.borderColor.green = 0.0;
			record.ref.borderColor.blue = 0.0;
			record.ref.borderColor.alpha = 0.0;
			record.ref.borderWidth = 0.0;
		}
		var shadow = computed != null ? node.nativeShadowDecoration() : null;
		if (computed != null && (shadow != null || node.hasStyleShadow())) {
			var sColor = shadow == null || shadow.color == null
				? computed.getColor(haxeon.ui.style.StyleProperty.ShadowColor) : shadow.color;
			var sX:Float = shadow == null || shadow.offsetX == null
				? computed.getNumber(haxeon.ui.style.StyleProperty.ShadowOffsetX) : shadow.offsetX;
			var sY:Float = shadow == null || shadow.offsetY == null
				? computed.getNumber(haxeon.ui.style.StyleProperty.ShadowOffsetY) : shadow.offsetY;
			var sBlur:Float = shadow == null || shadow.blurRadius == null
				? computed.getNumber(haxeon.ui.style.StyleProperty.ShadowBlur) : shadow.blurRadius;
			var sSpread:Float = shadow == null || shadow.spread == null
				? computed.getNumber(haxeon.ui.style.StyleProperty.ShadowSpread) : shadow.spread;
			record.ref.shadowColor.red = cast sColor.red;
			record.ref.shadowColor.green = cast sColor.green;
			record.ref.shadowColor.blue = cast sColor.blue;
			record.ref.shadowColor.alpha = cast sColor.alpha;
			record.ref.shadowOffsetX = cast sX;
			record.ref.shadowOffsetY = cast sY;
			record.ref.shadowBlurSigma = cast(sBlur > 0.0 ? sBlur * 0.5 : 0.0);
			record.ref.shadowSpread = cast sSpread;
		} else {
			record.ref.shadowColor.red = 0.0;
			record.ref.shadowColor.green = 0.0;
			record.ref.shadowColor.blue = 0.0;
			record.ref.shadowColor.alpha = 0.0;
			record.ref.shadowOffsetX = 0.0;
			record.ref.shadowOffsetY = 0.0;
			record.ref.shadowBlurSigma = 0.0;
			record.ref.shadowSpread = 0.0;
		}
		record.ref.textOffset = textOffset;
		record.ref.textLength = textLength;
		var textColor = node.textColor;
		record.ref.textColor.red = cast textColor.red;
		record.ref.textColor.green = cast textColor.green;
		record.ref.textColor.blue = cast textColor.blue;
		record.ref.textColor.alpha = cast textColor.alpha;
		record.ref.fontFamily = nodeTextStyle.font.rawValue;
		record.ref.fontSize = cast nodeTextStyle.fontSize;
		record.ref.letterSpacing = cast nodeTextStyle.letterSpacing;
		record.ref.fontWeight = nodeTextStyle.fontWeight.value;
		record.ref.fontStyle = nodeTextStyle.fontStyle.rawValue;
		var lineHeight:Float = nodeParagraphStyle.lineHeight ?? 0.0;
		record.ref.lineHeight = cast lineHeight;
		record.ref.textWrap = nodeParagraphStyle.wrap.rawValue;
		record.ref.textAlignment = nodeParagraphStyle.alignment.rawValue;
		record.ref.textDirection = nodeParagraphStyle.direction.rawValue;
		record.ref.tabWidth = nodeParagraphStyle.tabWidth;
		var transform = style.transform;
		record.ref.transform.a = cast transform.a;
		record.ref.transform.b = cast transform.b;
		record.ref.transform.c = cast transform.c;
		record.ref.transform.d = cast transform.d;
		record.ref.transform.tx = cast transform.tx;
		record.ref.transform.ty = cast transform.ty;
		record.ref.transformOriginX = cast style.transformOriginX;
		record.ref.transformOriginY = cast style.transformOriginY;
		record.ref.zIndex = style.zIndex;
		record.ref.contentRevision = node.contentRevision;
		record.ref.geometryRevision = node.geometryRevision;
		record.ref.compositeRevision = node.compositeRevision;
	}

	/** Appends `node`'s whole subtree, in tree order, as a full transaction carries it. */
	function appendNode(node:RenderNode, parent:Int):Void {
		if (node == null)
			throw Exception("Layout tree contains a duplicate or cyclic node");
		if (node.encodeStamp == encodeStamp)
			throw Exception("Layout tree contains a duplicate or cyclic node");
		if (treeIndex.get(node.nodeId) >= 0) throw Exception("Layout node IDs must be unique");
		node.encodeStamp = encodeStamp;
		var position = treeCount++;
		treeIndex.set(node.nodeId, position);
		captureContent(node);
		appendRecord(node, parent);
		for (child in node.children) appendNode(child, position);
	}

	/**
	 * Collects a patch. Content whose version moved marks its node first; then a descent of the marked subtrees writes
	 * the records of the nodes marked changed or placed, and for each parent marked with changed children its child
	 * list and the new subtrees under it (and a new root). The nodes that left are found from those parents: the
	 * children they had removed, and the children of the nodes they replaced.
	 */
	function encodePatch(root:RenderNode, layout:haxeon.ui.layout.LayoutSolver):Void {
		addedIds.clear();
		removedSet.clear();
		addedCount = 0;
		layout.contentNodesInto(intrinsicNodes);
		for (node in intrinsicNodes) captureContent(node);
		meet(root);
		if (!known(root)) admit(root);
		else descend(root);
		for (parent in keptParents) {
			var removed = parent.removedChildren;
			if (removed != null) {
				for (child in removed) leave(child);
			}
			leaveReplaced(parent.replaced);
		}
		// Another root leaves; so does a root of the same ID that a root admitted in its place took the place of.
		var previousRoot = submittedRootNode;
		if (previousRoot != null) leave(previousRoot);
		treeCount = submittedCount + addedCount - removedIds.length;
	}

	/**
	 * Writes what `node`'s marks show, a node submitted or one replacing a submitted node, and descends to its marked
	 * children and to the replacements below.
	 */
	function descend(node:RenderNode):Void {
		// It is in the tree: a parent it left (a tooltip lifted into an overlay) must not also remove it.
		meet(node);
		if (node.replaced != null) {
			node.settleReplacement();
			replacements.push(node);
		}
		var marks = node.marks;
		if (marks & (RenderNode.InputsChanged | RenderNode.PlacementChanged | RenderNode.OrderChanged) != 0)
			appendChanged(node);
		if (marks & RenderNode.ChildrenChanged != 0 && node.parentStamp != encodeStamp) {
			node.parentStamp = encodeStamp;
			changedParents.push(node);
			keptParents.push(node);
			for (child in node.children) {
				meet(child);
				if (!known(child)) admit(child);
			}
		}
		if (marks & (RenderNode.ChangedBelow | RenderNode.PlacedBelow | RenderNode.ChildrenChanged) != 0) {
			for (child in node.children) {
				if ((child.marks != 0 || child.replaced != null) && addedIds.get(child.nodeId) < 0) descend(child);
			}
		}
	}

	/** Notes `node` as in the tree, met under a parent whose children changed or in a new subtree. */
	inline function meet(node:RenderNode):Void {
		treeIndex.set(node.nodeId, 0);
		node.encodeStamp = encodeStamp;
	}

	/**
	 * Appends `node`, which is not submitted, with its subtree, descending to submitted nodes it has moved into it. Its
	 * ID counts as added until a submitted node of it is found to have left (`leave`); `addedIds` keeps where its record
	 * is.
	 */
	function admit(node:RenderNode):Void {
		if (addedIds.get(node.nodeId) >= 0) return;
		addedIds.set(node.nodeId, nodeCount);
		addedCount++;
		appendChanged(node);
		if (node.children.length > 0) {
			node.parentStamp = encodeStamp;
			changedParents.push(node);
		}
		for (child in node.children) {
			meet(child);
			if (!known(child)) admit(child);
			else if (child.marks != 0 || child.replaced != null) descend(child);
		}
	}

	/**
	 * Removes `node`, a node that was in the tree, unless it still is or another node of its ID took its place, and looks
	 * the same way at the nodes that were below it. A replacement accounts for the children of the node it replaced
	 * itself. A node admitted in its place, as new, does not: it updates the record of the ID instead of adding one and
	 * sends its child list, and the submitted node's children it does not have leave.
	 */
	function leave(node:RenderNode):Void {
		if (node.encodeStamp == encodeStamp || node.encodeStamp == -encodeStamp) return;
		node.encodeStamp = -encodeStamp;
		var submitted = submittedOf(node);
		var id = node.nodeId;
		if (treeIndex.get(id) >= 0) {
			var added = addedIds.get(id);
			if (added < 0) return;
			if (submitted != null && removedSet.get(id) < 0) {
				removedSet.set(id, 0);
				unsubmitted.push(submitted);
				addedCount--;
				var standIn = nodes[added];
				if (standIn.parentStamp != encodeStamp) {
					standIn.parentStamp = encodeStamp;
					changedParents.push(standIn);
				}
			}
		} else if (submitted != null && removedSet.get(id) < 0) {
			removedSet.set(id, 0);
			removedIds.push(id);
			unsubmitted.push(submitted);
		}
		for (child in node.children) leave(child);
		var removed = node.removedChildren;
		if (removed != null) {
			for (child in removed) leave(child);
		}
		leaveReplaced(node.replaced);
	}

	/** Looks at the children `replaced` (a node another took the place of) and the nodes it replaced had, and their removals. */
	function leaveReplaced(replaced:Null<RenderNode>):Void {
		var at = replaced;
		while (at != null) {
			for (child in at.children) leave(child);
			var removed = at.removedChildren;
			if (removed != null) {
				for (child in removed) leave(child);
			}
			at = at.replaced;
		}
	}

	/** Takes up a content version that moved since the node was compared, which marks it; returns whether it did. */
	function captureContent(node:RenderNode):Bool {
		var content = node.intrinsicContent;
		if (content == null) return false;
		if (!patch) intrinsicNodes.push(node);
		if (!captureContentVersions) return false;
		var version = content.getVersion();
		if (version == node.measureVersion) return false;
		node.measureVersion = version;
		return true;
	}

	/** Appends a patch record for `node`, once. */
	function appendChanged(node:RenderNode):Void {
		if (node.recordedStamp == encodeStamp) return;
		node.recordedStamp = encodeStamp;
		appendRecord(node, -1);
	}

	/** Checks `node`'s record and writes it, with its text as layout shows it, after the records written before. */
	function appendRecord(node:RenderNode, parent:Int):Void {
		validate(node);
		var index = nodeCount++;
		if (index == nodes.length) nodes.push(node);
		else nodes[index] = node;
		var into = store, layout = solver;
		if (into == null || layout == null) return;
		var shown = layout.shownText(node.nodeId);
		var value = shown ?? (node.text == null ? "" : node.text);
		var length = value.byteLength();
		var runs = shown != null ? layout.shownRuns(node.nodeId) : node.textRuns;
		styles.truncate(0);
		var shapingRuns = 0, paintRuns = 0;
		if (runs != null) {
			// Runs that all shape with the node's own style write no shaping tables: the record's style shapes it.
			if (runs.shapesApartFrom(node.peekTextStyle())) {
				for (run in runs.shaping) {
					if (styleIndex(run) < 0) styles.push(run);
				}
				shapingRuns = runs.shaping.length;
			}
			paintRuns = runs.paint.length;
		}
		var runWords = styles.length * LayoutSceneStore.ShapingStyleWords + shapingRuns
			* LayoutSceneStore.ShapingRunWords
			+ paintRuns * LayoutSceneStore.PaintRunWords;
		into.reserve(nodeCount, 0, textUsed + length, runsUsed + runWords);
		if (length > 0 && value.writeUtf8(unsafe {
			into.text.asSpan()
		}, textUsed) != length) {
			throw Exception("Layout text does not match its UTF-8 length");
		}
		var record = into.nodes.at(index);
		unsafe {
			writeRecord(record, node, parent, textUsed, length, layout);
			textUsed += length;
			record.ref.runOffset = runWords == 0 ? 0 : runsUsed;
			record.ref.shapingStyleCount = styles.length;
			record.ref.shapingRunCount = shapingRuns;
			record.ref.paintRunCount = paintRuns;
		}
		if (runs != null && runWords > 0) writeRuns(into, runs, shapingRuns > 0);
	}

	/** A run for each distinct style of the record being written, object size included, in the order runs first use them. */
	final styles:Array<TextShapingRun> = [];

	/** Where `run`'s style is in `styles`; -1 when it is not. */
	function styleIndex(run:TextShapingRun):Int {
		for (index in 0...styles.length) {
			var known = styles[index];
			if (known.style == run.style && known.objectWidth == run.objectWidth
				&& known.objectHeight == run.objectHeight) {
				return index;
			}
		}
		return -1;
	}

	/** Writes the run tables of the record being written, `styles` its distinct styles, after those written before. */
	function writeRuns(into:LayoutSceneStore, runs:TextRuns, shaping:Bool):Void {
		var cursor = runsUsed;
		unsafe {
			for (styled in styles) {
				var style = styled.style;
				var entry:RawPtr<LayoutTextShapingStyle> = into.runs.at(cursor).castTo();
				entry.ref.fontFamily = style.font.rawValue;
				entry.ref.fontSize = cast style.fontSize;
				entry.ref.letterSpacing = cast style.letterSpacing;
				entry.ref.fontWeight = style.fontWeight.value;
				entry.ref.fontStyle = style.fontStyle.rawValue;
				entry.ref.objectWidth = cast styled.objectWidth;
				entry.ref.objectHeight = cast styled.objectHeight;
				cursor += LayoutSceneStore.ShapingStyleWords;
			}
			if (shaping) {
				for (run in runs.shaping) {
					var entry:RawPtr<LayoutTextRun> = into.runs.at(cursor).castTo();
					entry.ref.start = run.start;
					entry.ref.end = run.end;
					entry.ref.kind = run.isObject()
						? UiLayoutTextRunKind.Object.rawValue : UiLayoutTextRunKind.Text.rawValue;
					entry.ref.style = styleIndex(run);
					cursor += LayoutSceneStore.ShapingRunWords;
				}
			}
			for (run in runs.paint) {
				var entry:RawPtr<LayoutTextPaintRun> = into.runs.at(cursor).castTo();
				var paint = run.paint;
				var color = paint.color, decorationColor = paint.decorationColor, mark = paint.mark;
				var flags = paint.decoration.bits;
				if (color != null) flags |= CanvasTextPaintFlag.Color.rawValue;
				if (decorationColor != null) flags |= CanvasTextPaintFlag.DecorationColor.rawValue;
				if (mark != null) flags |= CanvasTextPaintFlag.Mark.rawValue;
				entry.ref.start = run.start;
				entry.ref.end = run.end;
				entry.ref.flags = flags;
				entry.ref.color = color == null ? 0 : color.toRgbaInt();
				entry.ref.decorationColor = decorationColor == null ? 0 : decorationColor.toRgbaInt();
				entry.ref.markColor = mark == null ? 0 : mark.toRgbaInt();
				cursor += LayoutSceneStore.PaintRunWords;
			}
		}
		runsUsed = cursor;
	}

	static function finite(value:Float):Bool {
		return value == value && value - value == 0.0;
	}

	static function validSpacing(value:Float):Bool {
		return finite(value) && value >= 0.0;
	}

	static function finitePositive(value:Float):Bool
		return finite(value) && value > 0.0;

	static function axisDescription(axis:LayoutAxis):String {
		return "[" + axis.sizing + "," + axis.value + "," + axis.min + "," + axis.max + ","
			+ axis.growWeight
			+ "]";
	}

	static function validAxis(axis:LayoutAxis):Bool {
		// A grow axis's value is its basis, negative for its content's size.
		if (!finite(axis.value) || (axis.value < 0.0 && axis.sizing != LayoutSizing.Grow) || !finite(axis.min)
			|| axis.min < 0.0 || !finite(axis.max)
			|| axis.max < 0.0 || !finite(axis.growWeight) || axis.growWeight <= 0.0) {
			return false;
		}
		if (axis.sizing == LayoutSizing.Percent)
			return axis.value <= 1.0 && axis.min == 0.0 && axis.max == 0.0 && axis.growWeight == 1.0;
		if (axis.sizing == LayoutSizing.Fixed)
			return axis.min == 0.0 && axis.max == 0.0 && axis.growWeight == 1.0;
		if (axis.sizing != LayoutSizing.Grow && axis.growWeight != 1.0)
			return false;
		return axis.max == 0.0 || axis.max >= axis.min;
	}
}
