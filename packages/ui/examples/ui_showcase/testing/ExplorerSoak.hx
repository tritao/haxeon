package testing;

import ExplorerCatalog;
import NativeKitUI;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import std.io.Stdio;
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
	static inline var TOUR_FRAMES_PER_PAGE = 3;

	var seed:Int;
	var pressed = false;

	public function new(seed:Int)
		this.seed = seed == 0 ? 1 : seed;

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
		if (frame < tourFrames()) {
			var pages = tourPages();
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
			context.key("down", key, modifiers);
			context.key("up", key, modifiers);
		} else if (roll < 86) {
			context.text("commit", typed[below(typed.length)]);
		} else if (roll < 95) {
			openRandomPage(explorer);
		} else if (roll < 97) {
			explorer.toggleTheme();
		} else {
			context.pointerLeave();
		}
		if (avoided.contains(explorer.state.selectedPage)) openRandomPage(explorer);
	}

	/** Brings the explorer to the same state at every checkpoint: the overview, light theme, nothing open or held, no inspector. */
	public function settle(explorer:UiExplorer):Void {
		var context = explorer.context;
		if (pressed) {
			context.pointerUp(0.0, 0.0, 0);
			pressed = false;
		}
		for (_ in 0...3) {
			context.key("down", UiKey.Escape);
			context.key("up", UiKey.Escape);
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
		explorer.openPage("overview");
	}

	/**
	 * What the renderer holds, by its own counts: the targets it keeps for surface producers, and its live GPU
	 * resources (created and not destroyed) beside those its bounded caches hold. The caches (targets, depth images,
	 * glyph atlas pages, uploaded images) fill up to their limits on their own, so the renderer reports what they hold
	 * and it is counted apart. With HAXEON_UI_SOAK_CENSUS set, the runtime's census also prints the live Haxe bytes by
	 * type, owner and root path to stderr, with these counts.
	 */
	public static function measure(explorer:UiExplorer, label:String):SoakMemory {
		var result = NativeKitUI.nkui_renderer_get_stats(@:privateAccess explorer.renderer.value);
		var stats = result.out_stats;
		inline function n(value:haxe.Int64):Float return haxe.Int64.toFloat(value);
		var cached = n(stats.get_cache_resources());
		var resources = n(stats.get_resource_creations()) - n(stats.get_resource_destructions());
		var gc = hl.Gc.stats();
		var reading = new SoakMemory(n(stats.get_surface_targets_live()), resources - cached, cached, gc.totalAllocated,
			gc.allocationCount, n(stats.get_image_bytes()), n(stats.get_render_target_bytes()));
		if (Environment.variable("HAXEON_UI_SOAK_CENSUS") != null) {
			census(label);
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
		census("released");
	}

	/**
	 * Begins counting allocations by type and sampling their call stacks, for `--ui-soak-alloc-census=<file>`: the
	 * frames between the two checkpoints, which `endAllocationCensus` writes. Counting sends every allocation through
	 * the ordinary allocator, so the run's times are not measurements. Read the file with `scripts/alloc-sites.py`.
	 */
	public static function beginAllocationCensus():Void
		hl.Gc.censusStart(ALLOCATION_SAMPLE_BYTES);

	/** Stops the census `beginAllocationCensus` began, before the checkpoint's own reading allocates, and writes it to `path`. */
	public static function endAllocationCensus(path:String):Void {
		hl.Gc.censusStop();
		hl.Gc.censusDump(path);
	}

	/** Allocated bytes between two sampled call stacks: a frame allocates about a hundred kilobytes. */
	static inline var ALLOCATION_SAMPLE_BYTES = 16384;

	static function census(label:String):Void {
		var text = haxe.io.Bytes.ofString(label);
		var bytes = haxe.io.Bytes.alloc(text.length + 1);
		bytes.blit(0, text, 0, text.length);
		bytes.set(text.length, 0);
		runtimeCensus(bytes.getData());
	}

	@:hlNative("std", "gc_census") static function runtimeCensus(label:hl.Bytes):Void {}

	function openRandomPage(explorer:UiExplorer):Void {
		var pages = tourPages();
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
