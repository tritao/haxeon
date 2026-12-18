import haxeon.ui.IntNodeMap;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;
import std.test.Expect;

@:access(haxeon.ui.core.BuildContext) @:access(haxeon.ui.core.ViewRoot) @:access(haxeon.ui.core.Key.KeyScope)
class RetainedWidgetIdMain {
	static var context:BuildContext;
	static var mounted:IntNodeMap<RenderNode>;
	static var childId:WidgetId;
	static var childScope:haxeon.ui.core.Key.KeyScope;
	static var abandonedScope:haxeon.ui.core.Key.KeyScope;
	public static function prepare():Void {
		context = new BuildContext(new StateStore());
		context.beginFrame();
		var root = new TrackedScope("cached", () -> new RetainedBody()).build(context).node();
		var owner = context.renderScopeAt(root);
		if (owner == null) throw new Exception("Fixture failed to mount its native scope");
		childId = root.children[0].id;
		childScope = owner.capturedScope;
		context.id("abandoned");
		abandonedScope = context.scope;
		context.stateStore.endFrame();
		context.beginFrame();
		if (context.keepAliveAt(new haxeon.ui.core.Key("cached"), TrackedScope.Kind) != root)
			throw new Exception("Keeping the body alive did not find it");
		context.stateStore.endFrame();
		mounted = new IntNodeMap(16);
		context.pruneKeyCaches(mounted, true);
		if (childScope.cachedWidgetId("child") != childId)
			throw new Exception("Pruning dropped a child ID of a retained native body");
		if (abandonedScope.cachedWidgetId("abandoned") != null) throw new Exception("Pruning retained an abandoned ID");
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
	public static function retainedWidgetIds():Void {
		prepare();
		if (perform(8) != 8) return Expect.fail("check 1");
		var performed = 0;
		Expect.noAllocations("retained-widget-ids", () -> performed = perform(1024));
		if (performed != 1024) return Expect.fail("check 2");
		context.beginFrame();
		context.stateStore.endFrame();
		context.pruneKeyCaches(mounted, true);
		if (childScope.cachedWidgetId("child") != null)
			throw new Exception("Disposed native body kept its child ID cache");
		context.dispose();
	}
}

@:test function retainedWidgetIds():Void
	RetainedWidgetIdMain.retainedWidgetIds();
@:access(haxeon.ui.core.ViewRoot) private class RetainedBody implements View {
	public function new() {}
	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("body"));
		root.add(context.createNode(context.id("child")));
		return root;
	}
}
