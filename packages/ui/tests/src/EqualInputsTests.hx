import haxeon.ui.IntNodeMap;
import haxeon.ui.component.LiveText;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import std.reactive.Signal;
import std.test.Expect;

/** A component kept while its key and value are equal, whatever builder each description brings. */
@:access(haxeon.ui.core.ViewRoot) struct PropsChild implements Component implements Equatable {
	public static final Kind = new StyleType("props-child");

	final key:String;
	final value:Int;
	final make:() -> View;
	public function new(key:String, value:Int, @:escaping make:() -> View) {
		this.key = key;
		this.value = value;
		this.make = make;
	}
	public function kind():StyleType
		return Kind;
	/** Whether `other` describes the same PropsChild. */
	public function equals(other:PropsChild):Bool {
		return key == other.key && value == other.value;
	}
	public function body(context:BuildContext):ViewRoot return make().build(context).node();
}

/** A component whose equality is synthesized from its fields, for the rebuild report to name the one that changed. */
@:access(haxeon.ui.core.ViewRoot) struct ExplainedChild implements Component implements Equatable {
	public static final Kind = new StyleType("explained-child");

	final label:String;
	final count:Int;
	final items:Array<Int>;

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot
		return context.createNode(context.rootId("explained"), LayoutVisualKind.Box);
}

/** A component whose equality says every two descriptions differ, though their fields are equal. */
@:access(haxeon.ui.core.ViewRoot) struct NeverEqualChild implements Component implements Equatable {
	public static final Kind = new StyleType("never-equal-child");

	final label:String;

	public function kind():StyleType
		return Kind;

	/** Never equal, whatever the fields: the report must see that every field is. */
	public function equals(other:NeverEqualChild):Bool
		return false;

	public function body(context:BuildContext):ViewRoot
		return context.createNode(context.rootId("never-equal"), LayoutVisualKind.Box);
}

@:access(haxeon.ui.core.ViewRoot) class Leaf implements View {
	final source:Signal<Int>;
	public static var builds = 0;
	public function new(source:Signal<Int>) this.source = source;
	public function build(context:BuildContext):ViewRoot {
		builds++;
		var _ = source.value;
		return context.createNode(context.rootId("leaf"), LayoutVisualKind.Box);
	}
}

@:access(haxeon.ui.core.ViewRoot) class ReparentContainer implements View {
	final child:View;
	public function new(child:View) this.child = child;
	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("container"), LayoutVisualKind.Box);
		root.add(child.build(context).node());
		return root;
	}
}

@:access(haxeon.ui.core.ViewRoot) class EmptyReparentBody implements View {
	public function new() {}
	public function build(context:BuildContext):ViewRoot return context.createNode(context.rootId("empty"),
		LayoutVisualKind.Box);
}

@:access(haxeon.ui.core.ViewRoot) class PlainHost implements View {
	final child:View;
	public function new(child:View) this.child = child;
	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("plain-host"), LayoutVisualKind.Box);
		root.add(child.build(context).node());
		return root;
	}
}

@:access(haxeon.ui.core.BuildContext) @:access(haxeon.ui.core.ViewRoot) class EqualInputsMain {
	public static function equalInputs():Void {
		var store = new StateStore();
		var context = new BuildContext(store, null, null, null, Theme.light());
		var source = new Signal<Int>(0);
		function build(value:Int):RenderNode {
			context.beginFrame();
			context.resetObserved();
			var view = new PropsChild("child", value, () -> new Leaf(source));
			var root = context.trackReads(() -> view.build(context).node());
			store.endFrame();
			return root;
		}
		var first = build(1);
		if (Leaf.builds != 1 || !source.hasFieldReaders(0)) return Expect.fail("check 1");
		var same = build(1);
		if (Leaf.builds != 1 || same != first) return Expect.fail("check 2");
		build(2);
		if (Leaf.builds != 2) return Expect.fail("check 3");
		source.value = 1;
		build(2);
		if (Leaf.builds != 3) return Expect.fail("check 4");
		context.beginFrame();
		store.endFrame();
		if (source.hasFieldReaders(0)) return Expect.fail("check 5");
		context.dispose();
		if (!nativeReparent()) return Expect.fail("check 6");
		if (!nativeChildReads()) return Expect.fail("check 7");
		if (!retainedBindingLifetime()) return Expect.fail("check 8");
	}

	/** Each body built again is put down to the first field that changed, and each disagreement of an equality with its fields is listed. */
	public static function explainedRebuilds():Void {
		var store = new StateStore();
		var context = new BuildContext(store, null, null, null, Theme.light());
		context.explainRebuilds = true;
		function build(view:View):Void {
			context.beginFrame();
			context.resetObserved();
			var _ = context.trackReads(() -> view.build(context).node());
			store.endFrame();
		}
		inline function unequal(key:String):Int return context.unequalByComponent.get(key) ?? 0;
		build(new ExplainedChild(label: "a", count: 1, items: [1, 2]));
		build(new ExplainedChild(label: "a", count: 1, items: [1, 2]));
		if (context.unequalByComponent.size() != 0) return Expect.fail("equal fields: no rebuild to explain");
		build(new ExplainedChild(label: "b", count: 1, items: [1, 2]));
		build(new ExplainedChild(label: "b", count: 2, items: [1, 2]));
		build(new ExplainedChild(label: "b", count: 2, items: [1, 3]));
		build(new ExplainedChild(label: "c", count: 3, items: [1, 3]));
		if (unequal("explained-child.label") != 2 || unequal("explained-child.count") != 1
			|| unequal("explained-child.items") != 1) {
			return Expect.fail('each field changed alone, then two: ${context.unequalByComponent}');
		}
		if (context.inputDisagreements.size() != 0) return Expect.fail("synthesized equality agrees with its fields");
		build(new NeverEqualChild(label: "a"));
		build(new NeverEqualChild(label: "a"));
		if (unequal("never-equal-child:equal") != 1 || context.inputDisagreements.get("never-equal-child:equal") != 1)
			return Expect.fail("an equality stricter than the fields is a disagreement");
		// Each description brings a closure of its own, which PropsChild's equality leaves out.
		var made = 0;
		for (_ in 0...2) {
			build(new PropsChild("child", 1, () -> {
				made++;
				return new EmptyReparentBody();
			}));
		}
		if (context.inputDisagreements.get("props-child.make") != 1)
			return Expect.fail("a body kept although a field it skips differs is a disagreement");
		if (made != 1) return Expect.fail('the kept body was built again: $made builds');
		context.dispose();
	}

	static function retainedBindingLifetime():Bool {
		var store = new StateStore();
		var context = new BuildContext(store, null, null, null, Theme.light());
		var revision = new Signal<Int>(0), value = new Signal<Int>(0);
		var view = new TrackedScope("retained-binding", () -> {
			var _ = revision.value;
			return new PropsChild("stable", 1, () -> new LiveText("text", () -> '${value.value}'));
		});
		context.beginFrame();
		var root = context.trackReads(() -> view.build(context).node());
		store.endFrame();
		revision.value = 1;
		context.beginFrame();
		context.flushComponentScopes(root);
		var mounted = new IntNodeMap<RenderNode>(16);
		root.walk(node -> mounted.set(node.id.value, node));
		context.retainComponentScopeState(mounted);
		store.endFrame();
		// The cache hit must retain the leaf's binding owner beyond the frame that touched it.
		context.beginFrame();
		context.retainComponentScopeState(mounted);
		store.endFrame();
		value.value = 1;
		context.flushBindings(root);
		var valid = value.hasFieldReaders(0) && root.text == "1";
		context.dispose();
		return valid;
	}

	static function nativeChildReads():Bool {
		var store = new StateStore();
		var context = new BuildContext(store, null, null, null, Theme.light());
		var source = new Signal<Int>(0), revision = new Signal<Int>(0);
		var view = new TrackedScope("read-boundary", () -> {
			var _ = revision.value;
			return new PropsChild("leaf", 1, () -> new Leaf(source));
		});
		context.beginFrame();
		var host = context.trackReads(() -> new PlainHost(view).build(context).node());
		store.endFrame();
		var count = Leaf.builds;
		revision.value = 1;
		context.flushComponentScopes(host);
		if (Leaf.builds != count) {
			println("Native read boundary cache refresh: builds=" + Leaf.builds + " expected=" + count);
			return false;
		}
		source.value = 1;
		context.flushComponentScopes(host);
		var valid = Leaf.builds == count + 1 && !context.hasPendingComponentScopes();
		if (!valid) {
			println("Native read boundary source refresh: builds=" + Leaf.builds + " expected="
				+ (count + 1) + " pending=" + context.hasPendingComponentScopes());
		}
		context.dispose();
		return valid;
	}

	static function nativeReparent():Bool {
		var store = new StateStore();
		var context = new BuildContext(store, null, null, null, Theme.light());
		var source = new Signal<Int>(0);
		var outerRevision = new Signal<Int>(0);
		var view = new TrackedScope("outer", () -> {
			var revision = outerRevision.value;
			if (revision >= 2) return new EmptyReparentBody();
			return new PropsChild("stable", 1,
				() -> new ReparentContainer(new TrackedScope("inner", () -> new Leaf(source))));
		});
		function mount():RenderNode {
			context.beginFrame();
			context.resetObserved();
			var root = context.trackReads(() -> view.build(context).node());
			var mounted = new IntNodeMap<RenderNode>(16);
			root.walk(node -> mounted.set(node.id.value, node));
			context.retainComponentScopeState(mounted);
			store.endFrame();
			context.pruneComponentScopes(mounted);
			return root;
		}
		var first = mount();
		var innerRoot = first.children[0];
		if (context.currentRoot(innerRoot) != innerRoot) return false;
		var count = Leaf.builds;
		var second = mount();
		if (Leaf.builds != count || first != second || second.children.length != 1) {
			println("Reparent remount: builds=" + Leaf.builds + " expected=" + count + " same=" + (first
				== second) + " children=" + second.children.length);
			return false;
		}
		outerRevision.value = 1;
		context.flushComponentScopes(second);
		if (Leaf.builds != count || context.currentRoot(second).children.length != 1) {
			println("Reparent retained refresh: builds=" + Leaf.builds + " expected=" + count);
			return false;
		}
		source.value = 1;
		context.flushComponentScopes(second);
		var valid = Leaf.builds == count + 1 && source.hasFieldReaders(0);
		valid = valid && context.currentRoot(innerRoot) != innerRoot
			&& context.currentRoot(innerRoot) == context.currentRoot(second).children[0];
		if (!valid) {
			println("Reparent child refresh: builds="
				+ Leaf.builds + " expected=" + (count + 1) + " readers=" + source.hasFieldReaders(0));
		}
		// Pruning swaps entries, so native storage order must not determine parent/child execution order.
		context.componentScopes.reverse();
		outerRevision.value = 2;
		source.value = 2;
		context.flushComponentScopes(second);
		valid = valid && Leaf.builds == count + 1 && !source.hasFieldReaders(0);
		if (!valid) {
			println("Reparent child removal: builds="
				+ Leaf.builds + " expected=" + (count + 1) + " readers=" + source.hasFieldReaders(0));
		}
		context.dispose();
		return valid;
	}
}

@:test function equalInputs():Void
	EqualInputsMain.equalInputs();

@:test function explainedRebuilds():Void
	EqualInputsMain.explainedRebuilds();
