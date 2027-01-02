package haxeon.ui;

import haxeon.platform.app.PlatformClock;
import haxeon.platform.window.Surface;
import haxeon.platform.window.SurfaceFrame;
import haxeon.platform.window.SurfaceFrameStep;
import haxeon.ui.LayoutContent;
import haxeon.ui.LayoutTransaction.LayoutSceneStore;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.TextStyle.TextShapingRun;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiFrameMetrics;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitCanvas;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitUI;
import std.bytes.Bytes;
import std.io.Stdio;

/** Batched bridge from a Haxe-owned render tree to NativeKit layout/rendering. */
class LayoutSession implements Disposable {
	/**
	 * Lays each submitted tree out and keeps its boxes; native builds the scene from its geometry (ADR 0009). It, the
	 * transactions and the reference solver keep what they kept for the submitted tree, so `forgetTree` replaces all four.
	 */
	var solver:haxeon.ui.layout.LayoutSolver = haxeon.ui.layout.LayoutSolver();
	var value:nkui_layout_session;
	var disposed:Bool;
	/** The native memory each publish writes the tree's records into, and verification the full tree's; mapped on first use. */
	var store:Null<LayoutSceneStore> = null;
	var transaction:LayoutTransaction = LayoutTransaction();
	var referenceTransaction:LayoutTransaction = LayoutTransaction();
	/** Compare the retained native tree with the full tree after every submit while retention verification is enabled. */
	public var verifyTransactions:Bool = false;

	/** Compare each retained solve with a full one of the same tree, throwing where they differ. */
	public var verifyLayout:Bool = false;

	/** Print a cost line for each submission (`UiDiagnostics.layoutCost`). */
	public var measureCost:Bool = false;

	var referenceSolver:Null<haxeon.ui.layout.LayoutSolver> = null;

	/** Content measurements this session's solves asked for, answered from earlier ones, and made. */
	var measureRequests:Int = 0;
	var measureHits:Int = 0;
	var measureCalls:Int = 0;

	/** Texts this session has measured or laid out with its fonts, by its solves or by `measureText` itself. */
	public private(set) var textMeasurements:Int = 0;

	/** Nodes the last solve laid out again; the others kept their layout from the solve before. */
	public private(set) var lastNodesLaidOut:Int = 0;
	/** How many nodes the last solve placed differently from before. */
	public private(set) var lastPlacementChanges:Int = 0;

	/** How many nodes the last solve laid out. */
	public function nodeCount():Int return solver.nodes;
	var measureFunction:Null<LayoutMeasureCallback>;
	// The nodes with renderable content, in tree order, and their content: arrays, which a frame walks without allocating.
	final renderableIds:Array<Int> = [];
	final renderables:Array<LayoutRenderableContent> = [];

	private function new(value:nkui_layout_session) {
		this.value = value;
		disposed = false;
		measureFunction = null;
	}

	/** A new session, with its own native layout state. */
	public static function create():LayoutSession {
		var made = NativeKitUI.nkui_layout_session_create();
		UiResult.check(made.status, "layoutSession.create");
		return LayoutSession(made.out_session);
	}

	/** Copies font paths/data and fallback policy into this session. */
	public function setFonts(fonts:FontCollection):Void {
		ensureLive();
		UiResult.check(NativeKitUI.nkui_layout_session_set_font_collection(value,
			fonts.nativeHandle()), "layoutSession.setFonts");
		solver.invalidate();
	}

	/** Measures Custom nodes without content of their own while a submit lays them out; null measures none. */
	public function setMeasureCallback(callback:Null<LayoutMeasureCallback>):Void {
		ensureLive();
		measureFunction = callback;
	}

	// Native measurement borrows these inputs only for the synchronous call.
	final measureStyle = new nkcanvas_text_style();
	final measureParagraph = new nkcanvas_paragraph_style();

	static final noShapingRuns = new nkcanvas_text_runBuffer(0);

	/**
	 * Measures `text` with this session's fonts into `out`: unwrapped when `width` is zero, else laid out at `width`.
	 * With `shaping` runs, which cover the text in order, they shape it and `textStyle` is not used.
	 */
	public function measureText(text:Null<String>, width:Float, textStyle:TextStyle, paragraphStyle:ParagraphStyle,
			out:haxeon.ui.layout.TextMeasure, ?shaping:Array<TextShapingRun>):Void {
		ensureLive();
		textMeasurements++;
		TextLayout.writeTextStyle(measureStyle, textStyle);
		TextLayout.writeParagraphStyle(measureParagraph, paragraphStyle);
		var runs = noShapingRuns;
		var usedScratch = false;
		defer if (usedScratch) TextLayout.clearShapingRuns();
		if (shaping != null && shaping.length > 0) {
			usedScratch = true;
			runs = TextLayout.nativeShapingRuns(shaping);
		}
		var result = NativeKitUI.nkui_layout_session_measure_text_packed(value, text ?? "", width,
			measureStyle, runs, measureParagraph);
		UiResult.check(result.status, "layoutSession.measureText");
		var measured = result.out_measure;
		out.width = measured.get_width();
		out.height = measured.get_height();
		out.baseline = measured.get_baseline();
		out.hasBaseline = measured.get_has_baseline() != 0;
	}

	/**
	 * The rectangles the code points `start` to `end` of `text` cover when it is laid out as `measureText` lays it out at
	 * `width`, relative to the text's origin, into `out` as x, y, width and height each; none for text at a width of
	 * zero. A range across lines or bidi runs has several.
	 */
	public function textRangeRects(text:Null<String>, width:Float, textStyle:TextStyle, paragraphStyle:ParagraphStyle,
			shaping:Null<Array<TextShapingRun>>, start:Int, end:Int, out:Array<Float>):Void {
		ensureLive();
		out.truncate(0);
		TextLayout.writeTextStyle(measureStyle, textStyle);
		TextLayout.writeParagraphStyle(measureParagraph, paragraphStyle);
		var runs = noShapingRuns;
		var usedScratch = false;
		defer if (usedScratch) TextLayout.clearShapingRuns();
		if (shaping != null && shaping.length > 0) {
			usedScratch = true;
			runs = TextLayout.nativeShapingRuns(shaping);
		}
		var result = NativeKitUI.nkui_layout_session_text_range_rects_packed(value, text ?? "", width,
			measureStyle, runs, measureParagraph, start, end);
		UiResult.check(result.status, "layoutSession.textRangeRects");
		var bytes:Bytes = result.out_buffer;
		var recordBytes = 20;
		if (bytes.length % recordBytes != 0) throw Exception("Text range geometry contains a truncated rectangle");
		for (index in 0...(bytes.length / recordBytes).toInt()) {
			var offset = index * recordBytes;
			if (bytes.getInt32(offset) != recordBytes)
				throw Exception("Text range geometry returned an unsupported record size");
			for (field in 0...4) out.push(bytes.getFloat(offset + 4 + field * 4));
		}
	}

	/**
	 * Lays `root` out without telling NativeKit: a frame may lay its tree out several times while geometry callbacks
	 * settle, and `publish` sends the one it settles on. With `retain`, only what the nodes' marks reach is laid out
	 * again (ADR 0011, section 6). A node's geometry is then made when asked (`RenderNode.resolved`).
	 */
	internal function solve(root:RenderNode, frame:LayoutFrame, retain:Bool = false):Void {
		ensureLive();
		if (frame == null) throw Exception("Layout session frame cannot be null");
		var started = measureCost ? PlatformClock.now() : 0.0;
		solver.attach(this, measureFunction);
		solver.solve(root, frame.width, frame.height, retain, frame.pixelScale);
		measureRequests += solver.measureRequests;
		measureHits += solver.measureHits;
		measureCalls += solver.measureCalls;
		#if !wasm
		if (verifyLayout && retain) {
			var reference = referenceSolver;
			if (reference == null) referenceSolver = reference = haxeon.ui.layout.LayoutSolver(false);
			reference.attach(this, measureFunction);
			reference.solve(root, frame.width, frame.height, false, frame.pixelScale);
			var difference = solver.differenceFrom(reference);
			if (difference != null) throw Exception("The retained layout differs from a full solve: " + difference);
		}
		#end
		lastNodesLaidOut = solver.nodesLaidOut;
		lastPlacementChanges = solver.placementChanges;
		solver.resolve();
		#if !wasm
		if (verifyLayout && retain) {
			var difference = solver.hitTestingDifference();
			if (difference != null)
				throw Exception("The kept hit-test bounds differ from rebuilt ones: " + difference);
		}
		if (measureCost) {
			_ = Stdio.stderr().writeText("layout-cost solve nodes=" + solver.nodes + " laidOut=" + solver.nodesLaidOut
				+ " solve=" + solver.solveSeconds
				+ " text="
				+ solver.textSeconds + " total=" + (PlatformClock.now() - started) + "\n");
		}
		#end
	}

	/**
	 * Sends NativeKit the tree last laid out by `solve` and its geometry: with `retain`, what the nodes' marks show
	 * changed since the last publish, else every node. Clears the marks.
	 */
	internal function publish(root:RenderNode, frame:LayoutFrame, retain:Bool = false):Void {
		ensureLive();
		var encodeStarted = measureCost ? PlatformClock.now() : 0.0;
		transaction.writeInto(sceneStore(), root, solver, retain, true);
		collectRenderableContents();
		var encodeFinished = measureCost ? PlatformClock.now() : 0.0;
		UiResult.check(NativeKitUI.nkui_layout_session_commit(value, frame.nativeValue()), "layoutSession.submit");
		#if !wasm
		if (verifyTransactions) verifyTree(root);
		#end
		transaction.commit();
		root.clearMarks();
		#if !wasm
		if (measureCost) {
			_ = Stdio.stderr().writeText("layout-cost haxe nodes=" + solver.nodes + " started=" + encodeStarted
				+ " encode="
				+ (encodeFinished - encodeStarted) + " decode=0\n");
			_ = Stdio.stderr().writeText("layout-delta updated=" + transaction.updatedCount() + " removed="
				+ transaction.removedCount() + " parents=" + transaction.parentCount() + "\n");
		}
		#end
	}

	/** Lays `root` out, sends it to NativeKit and returns its resolved geometry, in tree order: for tests and tools. */
	@:allow(LayoutSessionSmoke)
	internal function submit(root:RenderNode, frame:LayoutFrame, retain:Bool = false):Array<ResolvedLayoutItem> {
		solve(root, frame, retain);
		publish(root, frame, retain);
		return solver.items();
	}

	/**
	 * Lets go of the submitted tree: the next publish sends the whole tree, as one built again from nothing replaces
	 * none of the submitted nodes, and new solvers lay it all out: nothing kept for the old tree reaches its nodes after.
	 */
	internal function forgetTree():Void {
		ensureLive();
		solver = haxeon.ui.layout.LayoutSolver();
		referenceSolver = null;
		transaction = LayoutTransaction();
		referenceTransaction = LayoutTransaction();
	}

	/** Compare a retained native tree against its complete Haxe input, without replacing the native tree. */
	public function verifyTree(root:RenderNode):Void {
		ensureLive();
		referenceTransaction.writeInto(sceneStore(), root, solver, false, false);
		UiResult.check(NativeKitUI.nkui_layout_session_verify(value), "layoutSession.verifyIncrementalTree");
	}

	/** The IDs of the nodes from the root down to the topmost one under (`x`, `y`) that takes the pointer, as last laid out. */
	public function hitTest(x:Float, y:Float):Array<Int> {
		var path:Array<Int> = [];
		hitTestInto(x, y, path);
		return path;
	}

	/** `hitTest` into caller-owned storage. */
	public function hitTestInto(x:Float, y:Float, path:Array<Int>):Void {
		ensureLive();
		if (path == null) throw Exception("Hit-test output storage cannot be null");
		solver.hitTest(x, y, path);
	}

	/** Returns pre-transform layout bounds of a node after the latest submission. */
	public function item(node:RenderNode):Rect {
		ensureLive();
		if (node == null)
			throw Exception("Layout item node cannot be null");
		var item = solver.itemOfId(node.nodeId);
		if (item == null) throw Exception('Layout item ${node.nodeId} is not present in the latest resolved frame');
		return item.bounds();
	}

	/** Content measurements this session's layout asked for, answered from earlier ones, and made. */
	public function measureStats():LayoutMeasureStats {
		ensureLive();
		return LayoutMeasureStats(measureRequests, measureHits, measureCalls);
	}

	/** Removes all Haxe custom-paint display lists from this session. */
	public function clearCustomPaints():Void {
		ensureLive();
		UiResult.check(NativeKitUI.nkui_layout_session_clear_custom_paints(value),
			"layoutSession.clearCustomPaints");
	}

	/** Removes one retained custom content display list without disturbing its composite plane. */
	public function clearCustomPaint(nodeId:Int):Void {
		ensureLive();
		if (nodeId <= 0)
			throw Exception("Custom paint node ID must be positive");
		UiResult.check(NativeKitUI.nkui_layout_session_clear_custom_paint(value, nodeId),
			"layoutSession.clearCustomPaint");
	}

	/** Removes one retained custom composite display list without disturbing its content plane. */
	public function clearCustomPaintComposite(nodeId:Int):Void {
		ensureLive();
		if (nodeId <= 0)
			throw Exception("Custom paint node ID must be positive");
		UiResult.check(NativeKitUI.nkui_layout_session_clear_custom_paint_composite(value, nodeId),
			"layoutSession.clearCustomPaintComposite");
	}

	/** Attaches a custom display list to a Custom layout node for ordered rendering. */
	public function setCustomPaint(nodeId:Int, displayList:DisplayList):Void {
		ensureLive();
		if (nodeId <= 0 || displayList == null || displayList.isDisposed())
			throw Exception("Custom paint requires a live display list and node ID");
		UiResult.check(NativeKitUI.nkui_layout_session_set_custom_paint(value, nodeId,
			displayList.nativeHandle()), "layoutSession.setCustomPaint");
	}

	/** Attaches framework-owned composite metadata around retained custom pixels. */
	public function setCustomPaintComposite(nodeId:Int, displayList:DisplayList):Void {
		ensureLive();
		if (nodeId <= 0 || displayList == null || displayList.isDisposed())
			throw Exception("Custom paint composite requires a live display list and node ID");
		UiResult.check(NativeKitUI.nkui_layout_session_set_custom_paint_composite(value, nodeId,
			displayList.nativeHandle()), "layoutSession.setCustomPaintComposite");
	}

	/** Selects vector or persistent GPU-raster rendering for a custom paint plane. */
	public function setCustomPaintCachePolicy(nodeId:Int, policy:NativeKitUI.UiLayoutCachePolicy):Void {
		ensureLive();
		if (nodeId <= 0)
			throw Exception("Custom paint cache policy is invalid");
		UiResult.check(NativeKitUI.nkui_layout_session_set_custom_paint_cache_policy(value,
			nodeId, policy), "layoutSession.setCustomPaintCachePolicy");
	}

	/** Selects vector or persistent GPU-raster rendering for a render-node subtree. */
	public function setCachePolicy(nodeId:Int, policy:NativeKitUI.UiLayoutCachePolicy):Void {
		ensureLive();
		if (nodeId <= 0)
			throw Exception("Render subtree cache policy is invalid");
		UiResult.check(NativeKitUI.nkui_layout_session_set_cache_policy(value, nodeId, policy),
			"layoutSession.setCachePolicy");
	}

	/** Executes the last submitted tree through the existing renderer backend. */
	public function render(renderer:Renderer, surface:Surface, frame:FrameInfo):Void {
		ensureLive();
		var started = RenderCost.time();
		updateRenderablePaints();
		if (RenderCost.enabled) RenderCost.renderable += PlatformClock.now() - started;
		var nativeStarted = RenderCost.time();
		UiResult.check(NativeKitUI.nkui_layout_session_render_frame(renderer.nativeHandle(), value,
			surface.nativeHandle(), frame.nativeValue(), false), "layoutSession.render");
		if (RenderCost.enabled) RenderCost.nativeCall += PlatformClock.now() - nativeStarted;
	}

	/** Executes the last submitted tree into a headless offscreen renderer with no window surface. */
	public function renderHeadless(renderer:Renderer, frame:FrameInfo, loadExisting:Bool = false):Void {
		ensureLive();
		var started = RenderCost.time();
		updateRenderablePaints();
		if (RenderCost.enabled) RenderCost.renderable += PlatformClock.now() - started;
		var nativeStarted = RenderCost.time();
		UiResult.check(NativeKitUI.nkui_layout_session_render_headless(renderer.nativeHandle(), value,
			frame.nativeValue(), loadExisting), "layoutSession.renderHeadless");
		if (RenderCost.enabled) RenderCost.nativeCall += PlatformClock.now() - nativeStarted;
	}

	/** Composites the last submitted tree over the current surface contents. */
	public function renderOverlay(renderer:Renderer, surface:Surface, frame:FrameInfo):Void {
		ensureLive();
		var started = RenderCost.time();
		updateRenderablePaints();
		if (RenderCost.enabled) RenderCost.renderable += PlatformClock.now() - started;
		var nativeStarted = RenderCost.time();
		UiResult.check(NativeKitUI.nkui_layout_session_render_frame(renderer.nativeHandle(), value,
			surface.nativeHandle(), frame.nativeValue(), true), "layoutSession.renderOverlay");
		if (RenderCost.enabled) RenderCost.nativeCall += PlatformClock.now() - nativeStarted;
	}

	/** Seals the submitted layout for ordered rendering into the acquired frame. */
	public function frameStep(renderer:Renderer, frame:SurfaceFrame, info:FrameInfo,
			loadExisting:Bool = true):SurfaceFrameStep {
		ensureLive();
		updateRenderablePaints();
		var made = NativeKitUI.nkui_frame_step_layout(renderer.nativeHandle(), value, frame.nativeHandle(),
			info.nativeValue(), loadExisting);
		UiResult.check(made.status, "layoutSession.frameStep");
		return SurfaceFrameStep(made.out_step);
	}

	/** How often layout-session frames compiled a render plan or reused the last one, and why each compile was needed.
		Cumulative; the reasons add up to `compiles`. */
	internal function planReuse():RenderPlanReuse {
		ensureLive();
		var result = NativeKitUI.nkui_layout_session_get_stats(value);
		UiResult.check(result.status, "layoutSession.planReuse");
		var stats = result.out_stats;
		return RenderPlanReuse(stats.get_render_plan_compiles().toFloat(),
			stats.get_render_plan_reuses().toFloat(),
			stats.get_render_plan_miss_epoch().toFloat(),
			stats.get_render_plan_miss_frame().toFloat(),
			stats.get_render_plan_miss_lists().toFloat(),
			stats.get_render_plan_miss_dependencies().toFloat(),
			stats.get_render_plan_miss_atlas().toFloat(),
			stats.get_render_plan_miss_unsettled().toFloat());
	}

	public function dispose():Void {
		if (disposed)
			return;
		var status = NativeKitUI.nkui_layout_session_destroy(value);
		disposed = true;
		// Destroying the session freed the store's memory.
		store = null;
		UiResult.check(status, "layoutSession.dispose");
	}

	/** Whether it was disposed. */
	public function isDisposed():Bool
		return disposed;

	function sceneStore():LayoutSceneStore {
		var current = store;
		if (current == null) store = current = LayoutSceneStore(value);
		return current;
	}

	function ensureLive():Void {
		if (disposed)
			throw Exception("Layout session has been disposed");
	}

	function collectRenderableContents():Void {
		renderableIds.truncate(0);
		renderables.truncate(0);
		// The transaction already visited every node in tree order and noted the ones with content.
		for (node in transaction.nodesWithIntrinsicContent()) {
			var content = node.intrinsicContent;
			if (content == null)
				continue;
			if (node.visualKind != LayoutVisualKind.Custom)
				throw Exception("Intrinsic content requires a Custom layout node");
			var renderable = content.asRenderable();
			if (renderable != null) {
				renderableIds.push(node.nodeId);
				renderables.push(renderable);
			}
		}
	}

	function updateRenderablePaints():Void {
		for (index in 0...renderableIds.length) {
			var nodeId = renderableIds[index], content = renderables[index];
			var geometry = solver.itemOfId(nodeId);
			if (geometry == null || !geometry.visible || geometry.width <= 0.0 || geometry.height <= 0.0
				|| geometry.clipBounds.width <= 0.0 || geometry.clipBounds.height <= 0.0) {
				continue;
			}
			var started = RenderCost.time(), encodedBefore = RenderCost.encode;
			var displayList = content.paint(geometry);
			if (RenderCost.enabled) {
				RenderCost.callbacks += PlatformClock.now() - started
					- (RenderCost.encode - encodedBefore);
			}
			setCustomPaint(nodeId, displayList);
		}
	}

}

/** Cumulative render plan compile and reuse counts, with the reason for each compile. */
internal class RenderPlanReuse {
	/** The session's layout changed. */
	public final missEpoch:Float;
	/** The frame size, scale, target or load mode changed. */
	public final missFrame:Float;
	/** A custom paint list, composite or cache policy changed. */
	public final missLists:Float;
	/** A text layout or render target the plan read changed. */
	public final missDependencies:Float;
	/** The session text engine's atlas, layout or fonts changed. */
	public final missAtlas:Float;
	/** The first plan, or one not yet confirmed by a second identical build. */
	public final missUnsettled:Float;

	public function new(public final compiles:Float, public final reuses:Float, missEpoch:Float, missFrame:Float,
			missLists:Float,
			missDependencies:Float, missAtlas:Float,
			missUnsettled:Float) {
		this.missEpoch = missEpoch;
		this.missFrame = missFrame;
		this.missLists = missLists;
		this.missDependencies = missDependencies;
		this.missAtlas = missAtlas;
		this.missUnsettled = missUnsettled;
	}
}
