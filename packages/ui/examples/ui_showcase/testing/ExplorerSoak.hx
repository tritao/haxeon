package testing;

import ExplorerCatalog;
import haxeon.ui.Renderer.RendererStats;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import nativekit.ffi.NativeKitUI;
import std.io.Stdio;
import std.memory.Collector;
import std.process.Environment;

/**
 * A seeded random walk of real input over the explorer (`--ui-soak`), after a tour of every page in both themes:
 * clicks, drags, wheel scrolls, keys and typed text anywhere in the window, page changes and theme switches, one action
 * a frame. Run long under the layout, render
 * and retention verification, it reaches sequences no scripted test does. Before a memory checkpoint `settle` brings
 * the explorer to one state, so what is measured there can be compared with another checkpoint.
 */
class ExplorerSoak {
	/** Pages that open a native window or web view: the walk leaves them for another page. */
	static final avoided = ["webview", "window-chrome"];
	static final keys:Array<UiKey> = [
		UiKey.Tab, UiKey.Tab, UiKey.Enter, UiKey.Space, UiKey.Escape, UiKey.Up, UiKey.Down, UiKey.Left, UiKey.Right,
		UiKey.PageDown, UiKey.PageUp, UiKey.Home, UiKey.End, UiKey.Backspace
	];
	static final typed = ["a", "Z", "7", " ", "é", "👋", "مرحبا", "こんにちは"];

	/** Frames the tour shows each page for, in each theme. */
	static inline final TOUR_FRAMES_PER_PAGE = 3;

	/** The pages the walk shows, listed once rather than each frame, so the walk adds no allocations to the measured ones. */
	final pages:Array<String>;

	/** Frames the opening tour takes; see `tourFrames`. */
	final tour:Int;

	var seed:Int;
	var pressed = false;

	public function new(seed:Int) {
		this.seed = seed == 0 ? 1 : seed;
		pages = tourPages();
		tour = pages.length * TOUR_FRAMES_PER_PAGE * 2;
	}

	/**
	 * Frames the opening tour takes: every page in the light theme, then in the dark one. A checkpoint after it reads
	 * what the renderer keeps once each page has been drawn, whatever the seed.
	 */
	public static function tourFrames():Int
		return tourPages().length * TOUR_FRAMES_PER_PAGE * 2;

	/**
	 * Takes the action for `frame`: the tour's page first, then one action at a random point of the `width` by `height`
	 * window.
	 */
	public function step(explorer:UiExplorer, frame:Int, width:Float, height:Float):Void {
		if (frame < tour) {
			var visit = (frame / TOUR_FRAMES_PER_PAGE).toInt();
			explorer.setLightTheme(visit < pages.length);
			explorer.openPage(pages[visit % pages.length]);
			return;
		}
		var context = explorer.context;
		var x = unit() * width, y = unit() * height;
		// A drag ends where the next action happens.
		if (pressed) {
			context.pointerMove(x, y);
			context.pointerUp(x, y, 0);
			pressed = false;
			return;
		}
		var roll = below(100);
		if (roll < 30) {
			context.pointerMove(x, y);
			context.pointerDown(x, y, 0);
			context.pointerUp(x, y, 0);
		} else if (roll < 37) {
			context.pointerMove(x, y);
			context.pointerDown(x, y, 0);
			pressed = true;
		} else if (roll < 52) {
			context.pointerMove(x, y);
		} else if (roll < 64) {
			context.scroll(x, y, 0.0, (unit() - 0.5) * 480.0);
		} else if (roll < 79) {
			var key = keys[below(keys.length)];
			var modifiers = below(4) == 0 ? UiModifier.Shift : UiModifier.empty();
			context.key(UiEventKind.KeyDown, key, modifiers);
			context.key(UiEventKind.KeyUp, key, modifiers);
		} else if (roll < 86) {
			context.text(UiEventKind.TextInput, typed[below(typed.length)]);
		} else if (roll < 95) {
			openRandomPage(explorer);
		} else if (roll < 96) {
			explorer.toggleTheme();
		} else if (roll < 97) {
			explorer.cycleTextScale();
		} else {
			context.pointerLeave();
		}
		if (avoided.contains(explorer.state.selectedPage)) openRandomPage(explorer);
	}

	/**
	 * Brings the explorer to the same state at every checkpoint: the overview, light theme, default text size, nothing
	 * open or held, no inspector.
	 */
	public function settle(explorer:UiExplorer):Void {
		var context = explorer.context;
		if (pressed) {
			context.pointerUp(0.0, 0.0, 0);
			pressed = false;
		}
		for (_ in 0...3) {
			context.key(UiEventKind.KeyDown, UiKey.Escape);
			context.key(UiEventKind.KeyUp, UiKey.Escape);
		}
		context.pointerLeave();
		var overlays = explorer.state.overlays;
		overlays.dialogOpen = false;
		overlays.popupOpen = false;
		overlays.menuOpen = false;
		// The inspector draws its own highlight and panel, so it is closed too.
		explorer.state.inspector.open = false;
		explorer.state.inspector.picking = false;
		explorer.setLightTheme(true);
		explorer.setTextScale(1.0);
		explorer.openPage("overview");
	}

	/**
	 * What the renderer holds, by its own counts: the targets it keeps for surface producers, and its live GPU
	 * resources (created and not destroyed) beside those its bounded caches hold. The caches (targets, depth images,
	 * glyph atlas pages, uploaded images) fill up to their limits on their own, so the renderer reports what they hold
	 * and it is counted apart. With HAXEON_UI_SOAK_CENSUS set, the runtime's census also prints the live Haxe bytes by
	 * type, owner and root path to stderr, with these counts.
	 */
	public static function measure(stats:RendererStats, label:String):SoakMemory {
		inline function n(value:Int64):Float return value.toFloat();
		var cached = n(stats.cacheResources);
		var resources = n(stats.resourceCreations) - n(stats.resourceDestructions);
		var reading = SoakMemory(n(stats.surfaceTargetsLive), resources - cached, cached,
			n(Collector.allocatedBytes()), n(Collector.allocations()), n(stats.imageBytes),
			n(stats.renderTargetBytes));
		if (Environment.variable("HAXEON_UI_SOAK_CENSUS") != null) {
			Collector.printLiveCensus(label);
			_ = Stdio.stderr().writeText('census $label renderer $reading\n');
		}
		return reading;
	}

	/**
	 * Why `after` shows the renderer holding more than at `before`, or null. Both are read in the same settled state,
	 * after a warm-up that visited every page, so what it holds for that state should be what it held then: a resource
	 * kept for a node or surface that is gone adds up over a long walk.
	 */
	public static function growth(before:SoakMemory, after:SoakMemory):Null<String> {
		if (after.surfaceTargets > before.surfaceTargets)
			return 'surface targets grew from ${before.surfaceTargets} to ${after.surfaceTargets}';
		if (after.uncachedResources > before.uncachedResources + 8)
			return 'GPU resources outside the caches grew from ${before.uncachedResources} to ${after.uncachedResources}';
		return null;
	}

	/** The nodes the explorer's build context has built so far. */
	public static function nodesBuilt(explorer:UiExplorer):Int
		return explorer.context.buildContext.nodesCreated;

	/** What the explorer's build context has done so far, for a checkpoint. */
	public static function build(explorer:UiExplorer):SoakBuild
		return SoakBuild(explorer.context.buildContext);

	/**
	 * What the walk allocated per frame between two checkpoints `frames` apart, in bytes and allocations, from the
	 * collector's own counts: comparable between runs of any length, unlike a sampled profile's window.
	 */
	public static function allocation(before:SoakMemory, after:SoakMemory, frames:Int):String {
		var bytes = (after.allocatedBytes - before.allocatedBytes) / frames;
		var count = (after.allocations - before.allocations) / frames;
		return 'allocated_per_frame=${(bytes / 1024).round().toInt()}KB allocations_per_frame=${count.round().toInt()}';
	}

	/**
	 * Releases the explorer's UI as a live host does before a patch that removes code, then prints the runtime's census
	 * of what is still alive under the label `released`. Nothing kept for the released tree may be in it: a stored
	 * closure it reaches makes such a patch fail, and the census's owner and path lines name what holds it. The soak's
	 * ctest fails when a render or layout node is listed.
	 */
	public static function releaseCheck(explorer:UiExplorer):Void {
		explorer.context.releaseRetained();
		Collector.printLiveCensus("released");
	}

	/**
	 * Begins counting allocations by type and sampling their call stacks, for `--ui-soak-alloc-census=<file>`: the
	 * frames between the two checkpoints, which `endAllocationCensus` writes. Counting sends every allocation through
	 * the ordinary allocator, so the run's times are not measurements. Read the file with `haxeon heap allocations`.
	 */
	public static function beginAllocationCensus():Void
		Collector.startCensus(ALLOCATION_SAMPLE_BYTES);

	/** Stops the census `beginAllocationCensus` began, before the checkpoint's own reading allocates, and writes it to `path`. */
	public static function endAllocationCensus(path:String):Void {
		Collector.stopCensus();
		Collector.writeCensus(path);
	}

	/** Allocated bytes between two sampled call stacks: a frame allocates about a hundred kilobytes. */
	static inline final ALLOCATION_SAMPLE_BYTES = 16384;

	function openRandomPage(explorer:UiExplorer):Void {
		explorer.openPage(pages[below(pages.length)]);
	}

	/** The catalog's pages the walk shows: all but the avoided ones. */
	static function tourPages():Array<String>
		return [for (page in ExplorerCatalog.all()) if (!avoided.contains(page.id)) page.id];

	/** The next number of a xorshift32 sequence. */
	function next():Int {
		var x = seed;
		x ^= x << 13;
		x ^= x >>> 17;
		x ^= x << 5;
		seed = x;
		return x;
	}

	function below(count:Int):Int {
		var value = next() % count;
		return value < 0 ? value + count : value;
	}

	function unit():Float
		return below(1 << 20) / (1 << 20);
}

/**
 * What each frame of a soak's window allocated against the nodes it built, from the collector's exact counts: a least-squares
 * line through them gives the cost every frame pays whatever it builds, and the cost of each node built; the frames that
 * built nothing read the first directly. It keeps sums, so taking a frame allocates nothing.
 */
class SoakFrameCosts {
	var lastAllocations:Int64;
	var lastNodes:Int;
	var frames = 0;
	var sumNodes = 0.0;
	var sumAllocations = 0.0;
	var sumNodesSquared = 0.0;
	var sumProducts = 0.0;
	var quietFrames = 0;
	var quietAllocations = 0.0;

	/** Starts at `nodes`, the nodes built so far (`ExplorerSoak.nodesBuilt`). */
	public function new(nodes:Int) {
		lastAllocations = Collector.allocations();
		lastNodes = nodes;
	}

	/** Takes the frame since the last one taken, or since this was made, by `nodes`, the nodes built so far. */
	public function frame(nodes:Int):Void {
		var allocations = Collector.allocations();
		var allocated = (allocations - lastAllocations).toFloat(), built = (nodes - lastNodes:Float);
		lastAllocations = allocations;
		lastNodes = nodes;
		frames++;
		sumNodes += built;
		sumAllocations += allocated;
		sumNodesSquared += built * built;
		sumProducts += built * allocated;
		if (built == 0) {
			quietFrames++;
			quietAllocations += allocated;
		}
	}

	/** The line and the quiet frames, as one soak report line. */
	public function summary():String {
		var spread = frames * sumNodesSquared - sumNodes * sumNodes;
		var perNode = spread == 0 ? 0.0 : (frames * sumProducts - sumNodes * sumAllocations) / spread;
		var fixed = frames == 0 ? 0.0 : (sumAllocations - perNode * sumNodes) / frames;
		var quiet = quietFrames == 0 ? 0.0 : quietAllocations / quietFrames;
		return 'frame_costs fixed=${fixed.round().toInt()} per_node=${(perNode * 10).round() / 10}'
			+ ' quiet_frames=$quietFrames quiet_allocations=${quiet.round().toInt()}';
	}
}

/**
 * What the build context had done by a soak checkpoint: nodes built, and component bodies kept, built again for unequal
 * inputs, built again because they were stale, and run again on their own; by component, the bodies built again or run
 * again, and the nodes each component's body runs built, those of the components they mounted included.
 */
class SoakBuild {
	final nodes:Int;
	final kept:Int;
	final rebuilt:Int;
	final stale:Int;
	final rerun:Int;
	final rebuiltBy:Map<String, Int>;
	final rerunBy:Map<String, Int>;
	final nodesBy:Map<String, Int>;
	final unequalBy:Map<String, Int>;

	public function new(context:haxeon.ui.core.BuildContext) {
		nodes = context.nodesCreated;
		kept = context.scopeBodiesKept;
		rebuilt = context.scopeBodiesRebuilt;
		stale = context.scopeBodiesStale;
		rerun = context.scopeBodiesRerun;
		rebuiltBy = context.rebuiltByComponent.copy();
		rerunBy = context.rerunByComponent.copy();
		nodesBy = context.nodesByComponent.copy();
		unequalBy = context.unequalByComponent.copy();
	}

	/** What happened per frame between this checkpoint and `after`, `frames` later, with the components doing most. */
	public function perFrame(after:SoakBuild, frames:Int):String {
		inline function rate(count:Int):String return '${(count * 10 / frames).round() / 10}';
		return 'build_per_frame nodes=${rate(after.nodes - nodes)} bodies_kept=${rate(after.kept - kept)}'
			+ ' bodies_rebuilt=${rate(after.rebuilt - rebuilt)} bodies_stale=${rate(after.stale - stale)}'
			+ ' bodies_rerun=${rate(after.rerun - rerun)} rebuilt_by=${top(rebuiltBy, after.rebuiltBy)}'
			+ ' rerun_by=${top(rerunBy, after.rerunBy)} nodes_by=${top(nodesBy, after.nodesBy)}'
			+ (after.unequalBy.size() == 0 ? "" : ' unequal_by=${top(unequalBy, after.unequalBy)}');
	}

	/** The eight components whose count grew most from `before` to `after`, as `name:count,...`. */
	static function top(before:Map<String, Int>, after:Map<String, Int>):String {
		var grown = [for (name => count in after) if (count > (before.get(name) ?? 0)) name];
		inline function growth(name:String):Int return (after.get(name) ?? 0) - (before.get(name) ?? 0);
		grown.sort((a, b) -> growth(b) - growth(a));
		return [for (name in grown.slice(0, 8)) '$name:${growth(name)}'].join(",");
	}
}

/** What the renderer held at a soak checkpoint, by its own counts. */
class SoakMemory {
	public final surfaceTargets:Float;
	public final uncachedResources:Float;
	public final cachedResources:Float;

	/** What the process had allocated in all, in bytes and in allocations. */
	public final allocatedBytes:Float;

	public final allocations:Float;

	/** The bytes of the GPU images the renderer holds, and of those that are render targets (color and depth). */
	public final imageBytes:Float;

	public final renderTargetBytes:Float;

	public function new(surfaceTargets:Float, uncachedResources:Float, cachedResources:Float, allocatedBytes:Float,
			allocations:Float, imageBytes:Float, renderTargetBytes:Float) {
		this.imageBytes = imageBytes;
		this.renderTargetBytes = renderTargetBytes;
		this.surfaceTargets = surfaceTargets;
		this.uncachedResources = uncachedResources;
		this.cachedResources = cachedResources;
		this.allocatedBytes = allocatedBytes;
		this.allocations = allocations;
	}

	public function toString():String
		return 'surface_targets=$surfaceTargets uncached_resources=$uncachedResources cached_resources=$cachedResources '
			+ 'image_mb=${(imageBytes / 1048576).round().toInt()} render_target_mb=${(renderTargetBytes / 1048576).round().toInt()}';
}
