import haxeon.ui.core.NodeId;
import haxeon.ui.core.StateStore;
import std.test.Expect;

/** Usage spans and resource sweep lists retain capacity across captures, compaction and refills. */
class StateStoreFlatMain {
	static var released = 0;
	static function release():Void released++;
	public static function stateStoreFlat():Void {
		var store = new StateStore(), ids = [for (i in 0...600) new NodeId(i + 1)];
		store.beginFrame();
		for (index in 0...400) {
			store.initialize(ids[index], index);
			store.onUnmount(ids[index], release);
		}
		store.endFrame();
		store.beginFrame();
		var outer = store.beginUsage();
		store.touch(ids[10]);
		var inner = store.beginUsage();
		store.touch(ids[20]);
		store.touch(ids[20]);
		var child = store.usedIdsSince(inner);
		if (child.length != 1 || child[0] != ResourceId.widget(ids[20])) return Expect.fail("check 1");
		store.finishUsage(inner);
		store.touch(ids[30]);
		var parent = store.usedIdsSince(outer);
		if (parent.length != 2
			|| parent[0] != ResourceId.widget(ids[10])
			|| parent[1] != ResourceId.widget(ids[30])) {
			return Expect.fail("check 2");
		}
		store.finishUsage(outer);
		for (index in 0...400) {
			if (index % 2 == 0) store.touch(ids[index]);
		}
		store.endFrame();
		if (released != 200 || store.diagnosticCounts().resources != 200) return Expect.fail("check 3");
		store.beginFrame();
		for (index in 0...400) {
			if (index % 2 == 0) store.touch(ids[index]);
		}
		for (index in 400...600) {
			store.initialize(ids[index], index);
			store.onUnmount(ids[index], release);
		}
		if (store.usageMarker() != 400) return Expect.fail("check 4");
		store.endFrame();
		if (released != 200 || store.diagnosticCounts().resources != 400) return Expect.fail("check 5");
		store.beginFrame();
		store.endFrame();
		if (released != 600 || store.diagnosticCounts().resources != 0) return Expect.fail("check 6");
		store.dispose();
	}
}

@:test function stateStoreFlat():Void
	StateStoreFlatMain.stateStoreFlat();
