import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;

@:access(haxeon.ui.core.BuildContext) @:access(haxeon.ui.core.ViewRoot) @:access(haxeon.ui.core.Key.KeyScope)
class RetainedWidgetIdMain {
	static var context:BuildContext;
	static var mounted:Map<Int, RenderNode>;
	static var childId:WidgetId;
	static var childScope:haxeon.ui.core.Key.KeyScope;
	static var abandonedScope:haxeon.ui.core.Key.KeyScope;
	public static function prepare():Void {
		context = new BuildContext(new StateStore());
		context.beginFrame();
		var marker = context.stateUsageMarker();
		var root = new TrackedScope("cached", () -> new RetainedBody()).build(context).node();
		var ids = context.stateIdsUsedSince(marker);
		var owner = context.renderScopeAt(root);
		if (owner == null) throw "Fixture failed to mount its native scope";
		childId = root.children[0].id;
		childScope = owner.capturedScope;
		context.id("abandoned");
		abandonedScope = context.scope;
		context.stateStore.endFrame();
		context.beginFrame();
		context.retainStateIds(ids);
		context.stateStore.endFrame();
		mounted = new Map();
		context.pruneKeyCaches(mounted, true);
		if (childScope.cachedWidgetId("child") != childId) throw "Pruning dropped a child ID of a retained native body";
		if (abandonedScope.cachedWidgetId("abandoned") != null) throw "Pruning retained an abandoned ID";
	}
	public static function perform(frames:Int):Int {
		for (_ in 0...frames) {
			context.idKeep.mountedOrHeld(mounted, context.stateStore);
			context.rootScope.pruneIds(context.idKeep);
			context.idKeep.clear();
			context.stateStore.prunePaths(mounted);
			if (childScope.cachedWidgetId("child") != childId) return -1;
		}
		return frames;
	}
	static function main():Int {
		prepare();
		if (perform(8) != 8) return 1;
		#if !wasm
		var before = hl.Gc.totalAllocated();
		#end
		if (perform(1024) != 1024) return 2;
		#if !wasm
		if (hl.Gc.totalAllocated() != before) return 3;
		#end
		context.beginFrame();
		context.stateStore.endFrame();
		context.pruneKeyCaches(mounted, true);
		if (childScope.cachedWidgetId("child") != null) throw "Disposed native body kept its child ID cache";
		context.dispose();
		return 42;
	}
}
@:access(haxeon.ui.core.ViewRoot) private class RetainedBody implements View {
	public function new() {}
	public function body(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("body"));
		root.add(context.createNode(context.id("child")));
		return root;
	}
}
