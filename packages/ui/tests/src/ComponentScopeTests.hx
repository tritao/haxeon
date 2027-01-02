import haxeon.ui.Insets;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import std.reactive.Signal;
import std.test.Expect;

/** Native structural ownership does not reconcile or redirect removed nodes. */
@:access(haxeon.ui.core.ViewRoot) class ComponentScopeMain {
	static function node(id:Int):RenderNode return new RenderNode(new NodeId(id));
	static function publish(context:BuildContext, root:RenderNode):Void {
		var instances = new IntNodeMap<RenderNode>(16);
		root.walk(node -> instances.set(node.id.value, node));
		context.beginLayoutSubmission(instances);
	}
	public static function componentScopes():Void {
		var primary = new Signal<Bool>(true), first = new Signal<Int>(1), second = new Signal<Int>(2);
		var context = new BuildContext(new StateStore(), null, null, null, Theme.light());
		context.beginFrame();
		var decoration = node(2), runs = 0;
		var component = new NativeScopeFixture("primary", build -> {
			var value = primary.value ? first.value : second.value;
			runs++;
			var result = build.createNode(build.rootId("body"));
			result.text = '${value + 10}';
			return result;
		});
		var modifier = new RootModifier();
		modifier.add(decoration);
		var root = component.place(context, modifier).node(), scope = context.componentScopeAt(root);
		if (scope == null) return Expect.fail("check 15");
		var old = root;
		scope.refresh();
		if (runs != 1
			|| context.patchedPriors().get(root.id.value) != null
			|| context.bindingRequestRevision != 0) {
			return Expect.fail("check 1");
		}
		publish(context, root);
		first.value = 3;
		if (context.bindingRequestRevision != 1) return Expect.fail("check 2");
		scope.refresh();
		root = context.currentRoot(root);
		if (runs != 2 || context.patchedPriors().get(root.id.value) != old
			|| context.bindingRequestRevision != 1 || root.children.length != 1 || root.children[0] != decoration
			|| old.parent != null || old.replacedBy != null || root.text != "13"
			|| !root.id.equals(old.id)) {
			return Expect.fail("check 3");
		}
		context.consumeBindingFrameRequest();
		primary.value = false;
		scope.refresh();
		if (first.hasFieldReaders(0) || !second.hasFieldReaders(0) || runs != 3) return Expect.fail("check 4");
		var before = context.bindingRequestRevision;
		first.value = 4;
		scope.refresh();
		if (context.bindingRequestRevision != before || runs != 3) return Expect.fail("check 5");
		scope.dispose();
		scope.dispose();
		if (primary.hasFieldReaders(0) || second.hasFieldReaders(0)) return Expect.fail("check 6");
		second.value = 5;
		scope.refresh();
		if (context.bindingRequestRevision != before || runs != 3) return Expect.fail("check 7");
		var recoverySource = new Signal<Int>(0);
		var recoveryRoot:Null<RenderNode> = null;
		var recoveryComponent = new NativeScopeFixture("recovering", build -> {
			var value = recoverySource.value;
			if (value == 1) {
				// A retained child can be detached while constructing the next body, before a later child fails.
				var placed = recoveryRoot;
				if (placed == null) throw new Exception("The scope refreshed before it was placed");
				placed.detach();
				throw new Exception("Expected scope failure");
			}
			var result = build.createNode(build.rootId("body"));
			result.text = '${41 + value}';
			return result;
		});
		var installed = recoveryComponent.place(context).node();
		recoveryRoot = installed;
		var recovering = context.componentScopeAt(installed);
		if (recovering == null) return Expect.fail("check 16");
		context.consumeBindingFrameRequest();
		var holder = node(40);
		holder.add(installed);
		recoverySource.value = 1;
		var failed = false;
		try recovering.refresh() catch (_:Exception) failed = true;
		if (!failed
			|| holder.children.length != 1 || holder.children[0] != installed
			|| installed.parent != holder) {
			return Expect.fail("check 8");
		}
		var failedRequests = context.bindingRequestRevision;
		context.consumeBindingFrameRequest();
		recoverySource.value = 2;
		if (context.bindingRequestRevision <= failedRequests) return Expect.fail("check 9");
		recovering.refresh();
		var recovered = context.currentRoot(installed);
		recoveryRoot = recovered;
		if (recovered.text != "43" || installed.parent != null
			|| holder.children[0] != recovered) {
			return Expect.fail("check 10");
		}
		recovering.dispose();
		if (recoverySource.hasFieldReaders(0)) return Expect.fail("check 11");
		context.endPatchFrame();
		var width = new Signal<Float>(80);
		var elementComponent = new NativeScopeFixture("element", build -> {
			var style = new LayoutStyle {
				width = LayoutAxis.fixed(width.value),
				height = LayoutAxis.fixed(24),
				padding = new Insets(4, 4, 4, 4),
				positioning = LayoutPositioning.Absolute,
				positionX = 7,
				zIndex = 2
			};
			return build.createNode(build.rootId("body"), LayoutVisualKind.Box, style);
		});
		var placement = new RootModifier();
		placement.zIndex = 9;
		var elementRoot = elementComponent.place(context, placement).node(),
			elementScope = context.componentScopeAt(elementRoot);
		if (elementScope == null) return Expect.fail("check 17");
		var element = elementRoot;
		if (elementRoot.style.width.value != 80 || elementRoot.style.height.value != 24
			|| elementRoot.style.positioning != LayoutPositioning.Absolute
			|| elementRoot.style.positionX != 7 || !elementRoot.hitTestSelf
			|| elementRoot.children.length != 0 || element.style.padding.left != 4
			|| elementRoot.style.zIndex != 9) {
			return Expect.fail("check 12");
		}
		publish(context, elementRoot);
		width.value = 100;
		elementScope.refresh();
		var previousElement = elementRoot;
		elementRoot = context.currentRoot(elementRoot);
		var prior = context.patchedPriors().get(elementRoot.id.value);
		if (prior == null || prior != previousElement || prior == elementRoot || prior.style.width.value != 80
			|| elementRoot.style.width.value != 100
			|| elementRoot.style.zIndex != 9) {
			return Expect.fail("check 13");
		}
		context.endPatchFrame();
		elementScope.refresh();
		if (context.patchedPriors().get(elementRoot.id.value) != null) return Expect.fail("check 14");
		elementScope.dispose();
		// Independent refreshes reuse mounted IDs; two fresh mounts in one build must still reject a duplicate key.
		context.beginFrame();
		var duplicate = new NativeScopeFixture("duplicate", build -> {
			var _ = first.value;
			return build.createNode(build.rootId("body"));
		});
		var installedRoot = duplicate.place(context).node(), installedOwner = context.componentScopeAt(installedRoot);
		var rejected = false;
		try duplicate.place(context).node() catch (error:Exception) rejected =
			('$error').contains("Two components of kind native-scope-fixture placed at");
		if (!rejected || installedOwner == null || installedOwner.disposed
			|| context.componentScopeAt(installedRoot) != installedOwner
			|| !first.hasFieldReaders(0)) {
			return Expect.fail("check 18");
		}
		context.dispose();
	}

	public static function remountAttachedSameRootDetaches():Void {
		var context = new BuildContext(new StateStore(), null, null, null, Theme.light());
		var retained:Null<RenderNode> = null;
		var first = new NativeScopeFixture("same-root-v1", build -> {
			var existing = retained;
			if (existing != null) return existing;
			var created = build.createNode(build.rootId("body"));
			created.text = "retained";
			retained = created;
			return created;
		});
		context.beginFrame();
		var mounted = first.place(context).node();
		var scope = context.componentScopeAt(mounted);
		if (scope == null || retained != mounted) return Expect.fail("remount check 1");
		var firstParent = node(90);
		firstParent.add(mounted);
		context.endPatchFrame();

		// Remounting with new inputs while returning the exact same retained root must detach it
		// so a parent component (e.g. ScrollView.body) can re-attach it cleanly.
		context.beginFrame();
		var second = new NativeScopeFixture("same-root-v1", build -> {
			var existing = retained;
			if (existing == null) throw new Exception("Expected retained root");
			return existing;
		});
		var remounted = second.place(context).node();
		if (remounted != mounted) return Expect.fail("remount check 2");
		if (remounted.parent != null || firstParent.children.length != 0) return Expect.fail("remount check 3");
		var secondParent = node(91);
		secondParent.add(remounted);
		if (remounted.parent != secondParent || secondParent.children.length != 1
			|| secondParent.children[0] != remounted) {
			return Expect.fail("remount check 4");
		}
		if (context.componentScopeAt(remounted) != scope) return Expect.fail("remount check 5");
		context.dispose();
	}
}

@:test function componentScopes():Void
	ComponentScopeMain.componentScopes();
@:test function remountAttachedSameRootDetaches():Void
	ComponentScopeMain.remountAttachedSameRootDetaches();
/** A test component supplies changing bodies; the native mount path supplies no callback adapters. */
@:access(haxeon.ui.core.ViewRoot) private struct NativeScopeFixture implements Component implements Equatable {
	public static final Kind = new StyleType("native-scope-fixture");

	final key:String;
	final make:(BuildContext) -> RenderNode;
	public function new(key:String, @:escaping make:(BuildContext) -> RenderNode) {
		this.key = key;
		this.make = make;
	}
	public function kind():StyleType
		return Kind;
	// Each fixture is placed at its own key, as a caller placing several would with `buildKeyed`.
	public function place(context:BuildContext, ?modifier:RootModifier):ViewRoot
		return context.buildKeyed(new Key(key), this, modifier);
	public function equals(other:NativeScopeFixture):Bool
		return key == other.key && make == other.make;
	public function body(context:BuildContext):ViewRoot return make(context);
}
