import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;

class KeyScopeTests {
	static function check(value:Bool, message:String):Void if (!value) throw message;
	public static function checkKeyScopes():Void {
		var root = new KeyScope();
		var a = root.child(new Key("a")), b = root.child(new Key("b"));
		var deep = a.child(new Key("deep"));
		var rootPath = root.widgetPath("root"), kept = a.widgetPath("keep"), nested = deep.widgetPath("keep");
		a.widgetPath("stale");
		b.widgetPath("stale");
		var original = a.widgetId("keep").value;
		check(root.cachedEntries() == 8, "all scopes and widget paths counted");
		check(root.prune(path -> path == rootPath || path == kept || path == nested),
			"live descendants retained");
		check(root.cachedEntries() == 5, "only removed scopes and paths discarded");
		check(root.child(new Key("a")) == a && a.child(new Key("deep")) == deep, "retained scopes keep identity");
		check(a.widgetId("keep").value == original, "retained widget ID stable");
		check(!root.prune(_ -> false) && root.cachedEntries() == 0, "empty tree fully pruned");
		var remounted = root.child(new Key("a"));
		check(remounted != a && remounted.widgetId("keep").value == original, "remount recreates deterministic ID");
		// An ID is the path's hash and caches nothing; the remounted scope keeps the path a build cached in it.
		var remountedPath = remounted.widgetPath("keep");
		for (_ in 0...20) {
			for (i in 0...8) root.child(new Key("branch" + i)).widgetPath("item");
			var branchPath = root.child(new Key("branch3")).widgetPath("item");
			root.prune(path -> path == remountedPath || path == branchPath);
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
				check(scope.widgetId(localKey).value == reference(scope.widgetPath(localKey)),
					'incremental ID of $localKey equals the whole path\'s hash');
		root.prune(_ -> false);
		// The build context walks its key caches only when something could have gone stale.
		var context = new BuildContext(new StateStore());
		var mounted = new Map<Int, RenderNode>();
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
		// Scopes that hold no widget only cache path strings: a few are left, a crowd of them is pruned.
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
