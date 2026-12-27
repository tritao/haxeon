import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import std.test.Expect;

/** Equal payloads in different resource domains must retain and dispose independently. */
@:access(haxeon.ui.core.StateStore) @:access(haxeon.ui.core.ViewRoot) class ScopeResourceIdMain {
	static var released = 0;
	static function release():Void released++;

	public static function scopeResourceIds():Void {
		var store = new StateStore(), context = new BuildContext(store);
		var widget = new NodeId(1);
		context.beginFrame();
		store.initialize(widget, 17);
		store.onUnmount(widget, release);
		var root = new TrackedScope("owner", () -> new ResourceBody()).build(context).node();
		var owner = context.componentScopeAt(root);
		if (owner == null || owner.resourceId.rawValue != widget.value) return Expect.fail("check 1");
		var resource = ResourceId.scope(owner.resourceId), state = ResourceId.widget(widget);
		if (!resource.isScope() || state.isScope() || resource == state) return Expect.fail("check 2");
		store.setOwnedStates(resource, [state]);
		store.endFrame();
		store.beginFrame();
		store.touchScope(owner.resourceId);
		store.endFrame();
		if (owner.disposed || !store.contains(widget) || released != 0) return Expect.fail("check 3");
		store.beginFrame();
		store.touch(widget);
		store.endFrame();
		if (!owner.disposed || !store.contains(widget) || released != 0) return Expect.fail("check 4");
		store.beginFrame();
		store.endFrame();
		if (store.contains(widget) || released != 1) return Expect.fail("check 5");
		context.dispose();
		store.dispose();
		boundaryPayloads();
	}

	static function boundaryPayloads():Void {
		var store = new StateStore();
		store.beginFrame();
		store.nextScopeId = 0x40000000;
		var high = store.beginScope();
		store.nextScopeId = 0x7fffffff;
		var last = store.beginScope();
		var first = store.beginScope();
		if (high.rawValue != 0x40000000 || last.rawValue != 0x7fffffff
			|| first.rawValue != 1) {
			throw new Exception("Scope resource counter lost its payload or wrap");
		}
		for (id in [high, last]) {
			var scope = ResourceId.scope(id), widget = ResourceId.widget(new NodeId(id.rawValue));
			if (!scope.isScope() || widget.isScope()
				|| scope == widget) {
				throw new Exception("Resource domains depend on the encoded sign");
			}
		}
		store.endFrame();
		store.dispose();
	}
}

@:test function scopeResourceIds():Void
	ScopeResourceIdMain.scopeResourceIds();
@:access(haxeon.ui.core.ViewRoot) private class ResourceBody implements View {
	public function new() {}
	public function build(context:BuildContext):ViewRoot return context.createNode(context.rootId("body"));
}
