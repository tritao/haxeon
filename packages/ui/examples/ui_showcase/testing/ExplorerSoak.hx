package testing;

import ExplorerCatalog;
import NativeKitUI;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;

/**
 * A seeded random walk of real input over the explorer (`--ui-soak`): clicks, drags, wheel scrolls, keys and typed
 * text anywhere in the window, page changes and theme switches, one action a frame. Run long under the layout, render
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

	var seed:Int;
	var pressed = false;

	public function new(seed:Int)
		this.seed = seed == 0 ? 1 : seed;

	/** Takes one action at a random point of the `width` by `height` window. */
	public function step(explorer:UiExplorer, width:Float, height:Float):Void {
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

	/** Brings the explorer to the same state at every checkpoint: the overview, light theme, nothing open or held. */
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
		explorer.setLightTheme(true);
		explorer.openPage("overview");
	}

	/**
	 * What the renderer holds, by its own counts: GPU resources alive (created and not destroyed), render targets,
	 * custom paint and raster cache. With HAXEON_UI_SOAK_CENSUS set, the runtime's census also prints the live Haxe
	 * bytes by type, owner and root path to stderr, with the renderer's resources, to compare checkpoints by.
	 */
	public static function measure(explorer:UiExplorer, label:String):SoakMemory {
		var result = NativeKitUI.nkui_renderer_get_stats(@:privateAccess explorer.renderer.value);
		var stats = result.out_stats;
		inline function n(value:haxe.Int64):Float return haxe.Int64.toFloat(value);
		var reading = new SoakMemory(n(stats.get_resource_creations()) - n(stats.get_resource_destructions()),
			n(stats.get_render_targets_live()), n(stats.get_images_live()), n(stats.get_custom_paint_nodes()),
			n(stats.get_custom_paint_bytes()), n(stats.get_raster_cache_entries()), n(stats.get_raster_cache_bytes()));
		if (Sys.getEnv("HAXEON_UI_SOAK_CENSUS") != null) {
			census(label);
			Sys.stderr().writeString('census $label renderer $reading\n');
		}
		return reading;
	}

	/**
	 * Why `after` shows the renderer holding more than at `before`, or null. Both are read in the same settled state,
	 * after a warm-up that visited every page, so what it holds for that state should be what it held then: a resource
	 * kept for a node that left the tree adds up over a long walk. The small margins absorb a cache's own churn.
	 */
	public static function growth(before:SoakMemory, after:SoakMemory):Null<String> {
		inline function grew(name:String, a:Float, b:Float, slack:Float):Null<String>
			return b > a + slack ? '$name grew from $a to $b' : null;
		return grew("live GPU resources", before.resources, after.resources, 8)
			?? grew("render targets", before.renderTargets, after.renderTargets, 4)
			?? grew("images", before.images, after.images, 4)
			?? grew("custom paint entries", before.customPaintNodes, after.customPaintNodes, 64)
			?? grew("raster cache entries", before.rasterEntries, after.rasterEntries, 4);
	}

	static function census(label:String):Void {
		var text = haxe.io.Bytes.ofString(label);
		var bytes = haxe.io.Bytes.alloc(text.length + 1);
		bytes.blit(0, text, 0, text.length);
		bytes.set(text.length, 0);
		runtimeCensus(bytes.getData());
	}

	@:hlNative("std", "gc_census") static function runtimeCensus(label:hl.Bytes):Void {}

	function openRandomPage(explorer:UiExplorer):Void {
		var pages = [for (page in ExplorerCatalog.all()) if (!avoided.contains(page.id)) page.id];
		explorer.openPage(pages[below(pages.length)]);
	}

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
	public final resources:Float;
	public final renderTargets:Float;
	public final images:Float;
	public final customPaintNodes:Float;
	public final customPaintBytes:Float;
	public final rasterEntries:Float;
	public final rasterBytes:Float;

	public function new(resources:Float, renderTargets:Float, images:Float, customPaintNodes:Float,
			customPaintBytes:Float, rasterEntries:Float, rasterBytes:Float) {
		this.resources = resources;
		this.renderTargets = renderTargets;
		this.images = images;
		this.customPaintNodes = customPaintNodes;
		this.customPaintBytes = customPaintBytes;
		this.rasterEntries = rasterEntries;
		this.rasterBytes = rasterBytes;
	}

	public function toString():String
		return 'resources=$resources render_targets=$renderTargets images=$images custom_paint=$customPaintNodes/$customPaintBytes'
			+ ' raster=$rasterEntries/$rasterBytes';
}
