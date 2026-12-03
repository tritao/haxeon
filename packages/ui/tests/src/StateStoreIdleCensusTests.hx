import haxeon.ui.core.StateStore;
import haxeon.ui.core.WidgetId;

/** Unchanged state's cleanup cycles allocate nothing. */
@:test function unchangedStateCleanupAllocatesNothing():Void {
	var store = new StateStore(), id = new WidgetId(1);
	store.initialize(id, 1);
	store.onUnmount(id, () -> {});
	for (_ in 0...3) {
		store.beginFrame();
		store.touch(id);
		store.endFrame();
	}
	Allocations.expectNone("state-cleanup", () -> for (_ in 0...100) {
		store.beginFrame();
		store.touch(id);
		store.endFrame();
	});
	store.dispose();
}
