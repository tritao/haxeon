import haxeon.ui.core.Key.KeyScope;
import haxeon.ui.core.Key.WidgetIdKeep;
import haxeon.ui.core.WidgetId;
import std.test.Expect;

/** Keeps the IDs of one parity of slots, or all of them. */
private class ParityKeep implements WidgetIdKeep {
	public var parity:Int = 0;
	public var all:Bool = false;

	public function new() {}

	public function keeps(id:Int):Bool return all || ((id - 1) & 1) == parity;
}

/**
 * The IDs a key scope keeps for a virtualized window: resolving the rows that stay and pruning what left allocates
 * nothing, and windows that keep alternating keep the scope's size.
 */
@:access(haxeon.ui.core.Key.KeyScope) class WidgetIdCacheCensus {
	static var scope:KeyScope;
	static var localKeys:Array<String>;
	static var ids:Array<WidgetId>;
	static var keep:ParityKeep;

	public static function prepare():Void {
		scope = KeyScope.root();
		localKeys = [];
		ids = [];
		keep = new ParityKeep();
		for (i in 0...256) {
			var localKey = "slot" + i;
			localKeys.push(localKey);
			var id = new WidgetId(i + 1);
			ids.push(id);
			scope.cacheWidgetId(scope.widgetPath(localKey), id);
		}
		if (scope.cachedIds() != 256) throw new Exception("Every cached ID is counted");
		// Windows that alternate drop the rows that left, with their paths, and stay the same size.
		for (frame in 0...8) {
			keep.parity = frame & 1;
			keep.all = false;
			for (i in 0...localKeys.length) if (scope.cachedWidgetId(localKeys[i]) == null)
				scope.cacheWidgetId(scope.widgetPath(localKeys[i]), ids[i]);
			scope.pruneIds(keep);
			if (scope.cachedIds() != 128
				|| scope.cachedEntries() != 128) throw new Exception("A prune keeps one parity and its paths");
			for (i in 0...localKeys.length) {
				var kept = scope.cachedWidgetId(localKeys[i]);
				if ((i & 1) == keep.parity ? kept != ids[i] : kept != null)
					throw new Exception("A prune keeps exactly what it keeps");
			}
		}
		keep.all = true;
	}

	/** Resolves the window's kept rows and prunes, `frames` times. */
	public static function perform(frames:Int):Int {
		for (_ in 0...frames) {
			for (i in 0...localKeys.length) {
				var kept = scope.cachedWidgetId(localKeys[i]);
				if ((i & 1) == keep.parity ? kept != ids[i] : kept != null) return -1;
			}
			scope.pruneIds(keep);
			if (scope.cachedIds() != 128) return -2;
		}
		return frames;
	}
}

/** Widget IDs cached by key are found and pruned without allocating. */
@:test function widgetIdCacheAllocatesNothing():Void {
	WidgetIdCacheCensus.prepare();
	Expect.equal(WidgetIdCacheCensus.perform(8), 8);
	var frames = 0;
	Expect.noAllocations("widget-id-cache", () -> frames = WidgetIdCacheCensus.perform(1024));
	Expect.equal(frames, 1024);
}
