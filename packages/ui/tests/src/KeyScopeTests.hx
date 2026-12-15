import haxeon.ui.IntNodeMap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.Key.KeyScope;
import haxeon.ui.core.Key.WidgetIdKeep;
import haxeon.ui.core.WidgetId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;

/** Keeps the IDs it was given. */
private class KeepIds implements WidgetIdKeep {
	final ids:Array<Int>;

	public function new(ids:Array<WidgetId>)
		this.ids = [for (id in ids) id.value];

	public function keeps(id:Int):Bool return ids.contains(id);
}

class KeyScopeTests {
	static function check(value:Bool, message:String):Void if (!value) throw message;

	/** Caches the ID of `localKey` in `scope`, as a build does, and returns it. */
	static function cache(scope:KeyScope, localKey:String):WidgetId {
		var id = scope.widgetId(localKey);
		@:privateAccess scope.cacheWidgetId(scope.widgetPath(localKey), id);
		return id;
	}
	public static function checkKeyScopes():Void {
		var root = KeyScope.root();
		var a = root.child(new Key("a")), b = root.child(new Key("b"));
		var deep = a.child(new Key("deep"));
		var rootId = cache(root, "root"), kept = cache(a, "keep"), nested = cache(deep, "keep");
		cache(a, "stale");
		cache(b, "stale");
		var original = kept.value;
		check(root.cachedEntries() == 8, "all scopes and widget paths counted");
		root.pruneIds(new KeepIds([rootId, kept, nested]));
		check(root.cachedEntries() == 5, "only removed scopes and paths discarded");
		check(root.child(new Key("a")) == a && a.child(new Key("deep")) == deep, "retained scopes keep identity");
		check(a.widgetId("keep").value == original, "retained widget ID stable");
		root.pruneIds(new KeepIds([]));
		check(root.cachedEntries() == 0, "empty tree fully pruned");
		var remounted = root.child(new Key("a"));
		check(remounted != a && remounted.samePath(a) && remounted.widgetId("keep").value == original,
			"remount recreates the same path and its deterministic ID");
		check(!remounted.samePath(b) && !deep.samePath(a) && !a.child(new Key("x")).samePath(b.child(new Key("x"))),
			"paths differing in any key or in depth differ");
		var remountedKeep = cache(remounted, "keep");
		for (_ in 0...20) {
			for (i in 0...8) cache(root.child(new Key("branch" + i)), "item");
			var branchItem = cache(root.child(new Key("branch3")), "item");
			root.pruneIds(new KeepIds([remountedKeep, branchItem]));
			check(root.cachedEntries() == 4,
				"compaction removes neighbouring stale branches without losing live branches");
		}
		// A scope's IDs are the hash of the whole path, carried from the scope's own: Unicode keys and nested scopes too.
		var reference = (path:String) -> {
			var bytes = haxe.io.Bytes.ofString(path), hash = -2128831035;
			for (index in 0...bytes.length) hash = (hash ^ bytes.get(index)) * 16777619;
			var value = hash & 0x7fffffff;
			return value == 0 ? 1 : value;
		};
		var unicode = root.child(new Key("ünï")).child(new Key("日本")).child(new Key("😀x"));
		for (scope in [root, a, unicode])
			for (localKey in ["k", "item:417", "ä", "名前", "🙂", "a|b:c"])
				check(scope.widgetId(localKey).value == reference(scope.widgetPath(localKey).toString()),
					'incremental ID of $localKey equals the whole path\'s hash');
		root.pruneIds(new KeepIds([]));
		// Two paths hashing alike get different IDs, and a path made again by a tree that dropped its scopes is the same
		// owner: the store compares paths key by key, not scope objects.
		var store = new StateStore();
		var first = KeyScope.root().child(new Key("one")).widgetPath("w");
		var other = KeyScope.root().child(new Key("two")).widgetPath("w");
		var firstId = store.resolveWidgetId(1000, first), otherId = store.resolveWidgetId(1000, other);
		check(firstId.value == 1000 && otherId.value == 1001, "a path hashing like another takes the next free ID");
		var again = KeyScope.root().child(new Key("one")).widgetPath("w");
		check(store.resolveWidgetId(1000, again).value == 1000, "the same path, made again, keeps its ID");
		// The build context walks its key caches only when something could have gone stale.
		var context = new BuildContext(new StateStore());
		var mounted = new IntNodeMap<RenderNode>(16);
		context.id("first");
		context.id("second");
		check(context.diagnosticKeyCounts().ids == 2 && context.keyCachePrunes == 0,
			"ids are cached before any pruning");
		context.pruneKeyCaches(mounted);
		check(context.keyCachePrunes == 0 && context.diagnosticKeyCounts().ids == 2,
			"a few cached ids wait for the caches to grow");
		context.pruneKeyCaches(mounted, true);
		check(context.diagnosticKeyCounts().ids == 0 && context.keyCachePrunes == 1,
			"ids of unmounted widgets are pruned");
		for (i in 0...BuildContext.ID_GROWTH_PRUNE - 1) context.id("grown" + i);
		context.pruneKeyCaches(mounted);
		check(context.keyCachePrunes == 1, "pruning waits until the caches have grown enough");
		context.id("last");
		context.pruneKeyCaches(mounted);
		check(context.keyCachePrunes == 2 && context.diagnosticKeyCounts().ids == 0,
			"caches grown enough are pruned of every unmounted id");
		// Scopes that hold no widget are left while few, and pruned once a crowd of them has collected.
		for (i in 0...10) context.withScope(new Key("few" + i), () -> 0);
		context.pruneKeyCaches(mounted);
		check(context.keyCachePrunes == 2 && context.diagnosticKeyCounts().paths == 10,
			"a few empty scopes are left for later");
		for (i in 0...300) context.withScope(new Key("many" + i), () -> 0);
		context.pruneKeyCaches(mounted);
		check(context.keyCachePrunes == 3 && context.diagnosticKeyCounts().paths == 0,
			"empty scopes are pruned once enough have collected");
		// An id dropped from nested scopes takes the scopes it leaves empty with it: no prune of the whole tree is needed.
		context.withScope(new Key("outer"), () -> context.withScope(new Key("inner"), () -> context.id("nested")));
		check(context.diagnosticKeyCounts().paths == 3, "a nested id caches its path and both scopes");
		context.pruneKeyCaches(mounted, true);
		check(context.diagnosticKeyCounts().ids == 0 && context.diagnosticKeyCounts().paths == 0,
			"a dropped id takes the scopes it left empty with it");
	}
}

@:test function keyScopes():Void
	KeyScopeTests.checkKeyScopes();
