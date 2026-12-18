import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.controls.IconButton;
import std.reactive.Signal;
import std.test.Expect;

/** A component that counts how often its body runs. */
private class Counted implements Component {
	public static final Kind = new StyleType("counted");

	public static var runs = 0;

	final label:String;
	final own:Signal<Int>;

	public function new(label:String, own:Signal<Int>) {
		this.label = label;
		this.own = own;
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Counted)) return false;
		var other:Counted = cast previous;
		return label == other.label && own == other.own;
	}

	public function body(context:BuildContext):ViewRoot {
		runs++;
		var style = new LayoutStyle {width = LayoutAxis.fixed(20 + own.value), height = LayoutAxis.fixed(20)};
		var node = context.createNode(context.rootId("counted"), LayoutVisualKind.Box, style);
		node.styleType = "counted-" + label;
		return node;
	}

}

private class Parent implements View {
	public final outer = new Signal<Int>(0);
	public final own = new Signal<Int>(0);
	public var label = "a";
	public var builds = 0;

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		builds++;
		var style = new LayoutStyle {width = LayoutAxis.fixed(200 + outer.value), height = LayoutAxis.fixed(100)};
		var root = context.createNode(context.rootId("parent"), LayoutVisualKind.Box, style);
		root.add(new Counted(label, own).build(context));
		return root;
	}
}

/** A caller that passes a new callback on every run, as most do. */
private class ClickParent implements View {
	public final outer = new Signal<Int>(0);
	public var generation = 0;
	public var clicked = -1;

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var run = ++generation;
		var style = new LayoutStyle {width = LayoutAxis.fixed(200 + outer.value), height = LayoutAxis.fixed(100)};
		var root = context.createNode(context.rootId("click-parent"), LayoutVisualKind.Box, style);
		root.add(new IconButton(IconName.Check, "Go", () -> clicked = run).build(context));
		return root;
	}
}

/** A parent run that describes a component with equal inputs keeps its body; changed inputs and its own reads rerun it. */
class ScopeSkipMain {
	static function counted(ui:UiContext):Null<RenderNode> {
		var root = ui.root;
		return root == null || root.children.length != 1 ? null : root.children[0];
	}

	public static function equalInputsSkipTheBody():Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(300, 200);
		var parent = new Parent();
		function build():View return parent;
		Counted.runs = 0;
		ui.submit(new KeyedRoot("skip", build), frame);
		var first = counted(ui);
		if (first == null || Counted.runs != 1) return Expect.fail("check 1");
		parent.outer.value = 1;
		ui.submit(new KeyedRoot("skip", build), frame);
		if (parent.builds != 2) return Expect.fail("check 2");
		if (Counted.runs != 1 || counted(ui) != first) return Expect.fail("check 3");
		parent.own.value = 5;
		ui.submit(new KeyedRoot("skip", build), frame);
		var rerun = counted(ui);
		if (Counted.runs != 2 || rerun == null || rerun.style.width.value != 25) return Expect.fail("check 4");
		parent.label = "b";
		parent.outer.value = 2;
		ui.submit(new KeyedRoot("skip", build), frame);
		var relabelled = counted(ui);
		if (Counted.runs != 3 || relabelled == null
			|| relabelled.styleType != "counted-b") return Expect.fail("check 5");
		parent.outer.value = 3;
		ui.submit(new KeyedRoot("skip", build), frame);
		if (Counted.runs != 3 || counted(ui) != relabelled) return Expect.fail("check 6");
		if (ui.verifyRetention(frame) != null) return Expect.fail("check 7");
		ui.dispose();
	}

	/** A new callback alone keeps the body, which then calls the newest one. */
	public static function newCallbackKeepsTheBody():Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(300, 200);
		var parent = new ClickParent();
		function build():View return parent;
		ui.submit(new KeyedRoot("click", build), frame);
		var root = ui.root;
		var button = root == null ? null : root.children[0];
		if (button == null) return Expect.fail("check 20");
		parent.outer.value = 1;
		ui.submit(new KeyedRoot("click", build), frame);
		root = ui.root;
		if (parent.generation != 2 || root == null || root.children[0] != button) return Expect.fail("check 21");
		var bounds = button.globalBounds();
		ui.pointerDown(bounds.x + 2, bounds.y + 2, 0);
		ui.pointerUp(bounds.x + 2, bounds.y + 2, 0);
		if (parent.clicked != 2) return Expect.fail("check 22");
		ui.dispose();
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function equalInputsSkipTheBody():Void
	ScopeSkipMain.equalInputsSkipTheBody();
#end

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function newCallbackKeepsTheBody():Void
	ScopeSkipMain.newCallbackKeepsTheBody();
#end
