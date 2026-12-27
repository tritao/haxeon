import haxeon.ui.IntNodeMap;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.Keyed;
import std.reactive.Signal;
import std.test.Expect;

@:access(haxeon.ui.core.ViewRoot) class ScopeLeaf implements View {
	public function new() {}
	public function build(context:BuildContext):ViewRoot return context.createNode(context.rootId("leaf"),
		LayoutVisualKind.Box);
}

/** A resource a leaf's mount holds, released with it. */
class ScopeResource implements Disposable {
	public function new() {}
	public function dispose():Void ScopeResourceLeaf.released++;
}

@:access(haxeon.ui.core.ViewRoot) class ScopeResourceLeaf implements Stateful<ScopeResource> {
	public static final Kind = new StyleType("scope-resource-leaf");

	final key:String;
	public static var released = 0;
	public function new(key:String) this.key = key;
	public function kind():StyleType
		return Kind;
	public function createState(context:BuildContext):ScopeResource return new ScopeResource();
	public function body(context:BuildContext, resource:ScopeResource):ViewRoot
		return context.createNode(context.rootId("resource-leaf"), LayoutVisualKind.Box);
}

@:test function trackedScopes():Void @:privateAccess {
	var store = new StateStore();
	var context = new BuildContext(store, null, null, null, Theme.light());
	var read = new Signal<Int>(1), unrelated = new Signal<Int>(0);
	var primary = new Signal<Bool>(true), alternate = new Signal<Int>(10);
	var runs = 0;
	context.beginFrame();
	var scope = new TrackedScope("value", () -> {
		var _ = primary.value ? read.value : alternate.value;
		runs++;
		return new ScopeLeaf();
	});
	var decoration = context.createNode(context.rootId("decoration"), LayoutVisualKind.Box);
	var modifier = new RootModifier();
	modifier.add(decoration);
	var root = context.trackReads(() -> context.build(scope, modifier).node());
	store.endFrame();
	if (runs != 1 || !read.hasFieldReaders(0)) return Expect.fail("check 1");
	unrelated.value = 1;
	if (context.hasPendingComponentScopes() || runs != 1) return Expect.fail("check 2");
	var instances = new IntNodeMap<RenderNode>(16);
	root.walk(node -> instances.set(node.id.value, node));
	context.beginLayoutSubmission(instances);
	read.value = 2;
	if (!context.hasPendingComponentScopes()) return Expect.fail("check 3");
	var previousChild = root;
	context.flushComponentScopes(root);
	root = context.currentRoot(root);
	if (context.patchedPriors().get(previousChild.id.value) != previousChild) return Expect.fail("check 13");
	if (runs != 2
		|| context.hasPendingComponentScopes() || root.children.length != 1
		|| decoration.parent != root) {
		return Expect.fail("check 4");
	}
	primary.value = false;
	context.flushComponentScopes(root);
	if (runs != 3 || read.hasFieldReaders(0) || !alternate.hasFieldReaders(0)) return Expect.fail("check 6");
	read.value = 3;
	if (context.hasPendingComponentScopes() || runs != 3) return Expect.fail("check 7");
	alternate.value = 11;
	context.flushComponentScopes(root);
	root = context.currentRoot(root);
	if (runs != 4 || decoration.parent != root || root.children.length != 1) return Expect.fail("check 8");
	var mounted = new IntNodeMap<RenderNode>(16);
	context.beginFrame();
	store.endFrame();
	context.pruneComponentScopes(mounted);
	if (read.hasFieldReaders(0) || primary.hasFieldReaders(0)
		|| alternate.hasFieldReaders(0)) {
		return Expect.fail("check 5");
	}
	var visible = new Signal<Bool>(true), childSource = new Signal<Int>(0), childRuns = 0;
	context.beginFrame();
	var nested = new TrackedScope("parent", () -> {
		if (!visible.value) return new ScopeLeaf();
		return new TrackedScope("child", () -> {
			var _ = childSource.value;
			childRuns++;
			return new ScopeLeaf();
		});
	});
	var nestedRoot = context.trackReads(() -> nested.build(context).node());
	store.endFrame();
	if (childRuns != 1 || !childSource.hasFieldReaders(0)) return Expect.fail("check 9");
	childSource.value = 1;
	visible.value = false;
	context.flushComponentScopes(nestedRoot);
	if (childRuns != 1 || childSource.hasFieldReaders(0)
		|| context.hasPendingComponentScopes()) {
		return Expect.fail("check 10");
	}
	var resourceChoice = new Signal<Bool>(true);
	context.beginFrame();
	var resources = new TrackedScope("resources", () -> {
		// Each leaf is placed at its own key, so another key is another mount with a resource of its own.
		var key = resourceChoice.value ? "a" : "b";
		return new Keyed(key, new ScopeResourceLeaf(key));
	});
	var resourceRoot = context.trackReads(() -> resources.build(context).node());
	store.endFrame();
	resourceChoice.value = false;
	context.flushComponentScopes(resourceRoot);
	context.beginFrame();
	resourceRoot = context.currentRoot(resourceRoot);
	var resourceNodes = new IntNodeMap<RenderNode>(16);
	resourceRoot.walk(node -> resourceNodes.set(node.id.value, node));
	context.retainComponentScopeState(resourceNodes);
	store.endFrame();
	if (ScopeResourceLeaf.released != 1) return Expect.fail("check 11");
	context.beginFrame();
	store.endFrame();
	if (ScopeResourceLeaf.released != 2) return Expect.fail("check 12");
	var replacementSource = new Signal<Int>(0), replacementRuns = 0;
	var rejectReplacement = false;
	// Each description has a new body, so a parent run builds it again rather than keeping the equal one.
	function replacement():TrackedScope return new TrackedScope("replacement", () -> {
		var _ = replacementSource.value;
		if (rejectReplacement) throw new Exception("expected replacement failure");
		replacementRuns++;
		return new ScopeLeaf();
	});
	context.beginFrame();
	var replacementRoot = context.trackReads(() -> replacement().build(context).node());
	store.endFrame();
	context.beginFrame();
	rejectReplacement = true;
	var failedReplacement = false;
	try context.trackReads(() -> replacement().build(context).node()) catch (_:Exception) failedReplacement = true;
	store.endFrame();
	rejectReplacement = false;
	if (!failedReplacement || !replacementSource.hasFieldReaders(0)) return Expect.fail("check 21");
	replacementSource.value = 1;
	context.flushComponentScopes(replacementRoot);
	if (replacementRuns != 2) return Expect.fail("check 22");
	context.beginFrame();
	replacementRoot = context.trackReads(() -> replacement().build(context).node());
	store.endFrame();
	replacementSource.value = 2;
	context.flushComponentScopes(replacementRoot);
	if (replacementRuns != 4) return Expect.fail("check 14");
	// A component kept alive while it is hidden keeps its resources through its owner.
	context.beginFrame();
	var cachedSource = new Signal<Int>(0), cachedRuns = 0;
	var cachedResource = new TrackedScope("cached-resource", () -> {
		var _ = cachedSource.value;
		cachedRuns++;
		return new Keyed("cached", new ScopeResourceLeaf("cached"));
	});
	var cachedRoot = context.trackReads(() -> cachedResource.build(context).node());
	store.endFrame();
	var releasedBeforeHide = ScopeResourceLeaf.released;
	context.beginFrame();
	if (context.keepAliveAt(new Key("cached-resource"), TrackedScope.Kind) != cachedRoot)
		return Expect.fail("check 19");
	store.endFrame();
	context.pruneComponentScopes(new IntNodeMap(16));
	if (ScopeResourceLeaf.released != releasedBeforeHide) return Expect.fail("check 15");
	cachedSource.value = 1;
	context.flushComponentScopes(null);
	if (cachedRuns != 1 || context.hasPendingComponentScopes()) return Expect.fail("check 16");
	// Built again after what it read changed, it runs again.
	context.beginFrame();
	context.trackReads(() -> cachedResource.build(context).node());
	store.endFrame();
	if (cachedRuns != 2 || !cachedSource.hasFieldReaders(0)) return Expect.fail("check 17");
	context.beginFrame();
	store.endFrame();
	context.pruneComponentScopes(new IntNodeMap(16));
	if (cachedSource.hasFieldReaders(0)
		|| ScopeResourceLeaf.released != releasedBeforeHide + 1) {
		return Expect.fail("check 18");
	}
	context.dispose();
}
