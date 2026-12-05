import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import std.reactive.Signal;
import std.test.Expect;

/**
 * A component whose body reads `label` and binds its box's background to `shade` and its width to `wide`: what the
 * binding reads is the binding's, so a change to it runs no body.
 */
@:access(haxeon.ui.core.ViewRoot) class ShadedBox implements View {
	public static var bodies = 0;
	public static var box:Null<RenderNode> = null;

	final shade:Signal<Float>;
	final wide:Signal<Bool>;
	final label:Signal<Int>;

	public function new(shade:Signal<Float>, wide:Signal<Bool>, label:Signal<Int>) {
		this.shade = shade;
		this.wide = wide;
		this.label = label;
	}

	public function scopeKey():Null<String> return "shaded";

	public function inputsEqual(previous:View):Bool return previous is ShadedBox;

	public function body(context:BuildContext):ViewRoot {
		bodies++;
		var style = new LayoutStyle();
		style.height = LayoutAxis.fixed(20.0 + label.value);
		var node = context.createNode(context.rootId("shaded-box"), LayoutVisualKind.Box, style);
		context.bindStyle(node, bound -> {
			bound.value.background = Color.rgba(shade.value, 0.0, 0.0, 1.0);
			if (wide.value) bound.value.width = LayoutAxis.fixed(200.0);
		});
		box = node;
		return node;
	}
}

/** A root holding the shaded box, or nothing. */
@:access(haxeon.ui.core.ViewRoot) class ShadedHost implements View {
	final child:Null<View>;

	public function new(child:Null<View>) this.child = child;

	public function body(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("host"), LayoutVisualKind.Box);
		if (child != null) root.add(child.build(context).node());
		return root;
	}
}

function shadeOf(node:Null<RenderNode>):Float return node == null ? -1.0 : node.layout.style.background.red;

function widthOf(node:Null<RenderNode>):Float {
	if (node == null) return -1.0;
	return node.layout.style.width.value;
}

/**
 * Runs the binding scenario: a binding's reads restyle its node with no body run, each run starts again from the body's
 * style, a body run binds the node it builds, and a binding whose component is gone reads and writes nothing. With
 * `verify`, each retained frame is also checked against a full one, which runs every body again and builds nodes of its
 * own, so only the counts and values of the run without it are checked.
 */
function shadedScenario(verify:Bool):Void {
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	if (verify) ui.verifyRetentionEvery = 1;
	var frame = new LayoutFrame(400.0, 300.0);
	var shade = new Signal(0.25), wide = new Signal(true), label = new Signal(0);
	var view = new ShadedHost(new ShadedBox(shade, wide, label));
	ShadedBox.bodies = 0;
	inline function check(bodies:Int, value:Float):Void {
		if (verify) return;
		Expect.equal(ShadedBox.bodies, bodies);
		Expect.equal(shadeOf(ShadedBox.box), value);
	}
	ui.submit(view, frame);
	check(1, 0.25);
	if (!verify) Expect.equal(widthOf(ShadedBox.box), 200.0);

	// What the binding reads restyles the node; the body does not run.
	shade.value = 0.75;
	ui.submit(view, frame);
	check(1, 0.75);

	// Each run starts from the body's style: a field the binding stops writing goes back to it.
	wide.value = false;
	ui.submit(view, frame);
	check(1, 0.75);
	if (!verify) Expect.that(widthOf(ShadedBox.box) != 200.0, "the width the binding no longer writes is the body's");

	// A body run binds the node it builds, with the binding's current values.
	var before = ShadedBox.box;
	label.value = 1;
	ui.submit(view, frame);
	check(2, 0.75);
	if (!verify) Expect.that(ShadedBox.box != before, "the body built a new node");
	shade.value = 0.5;
	ui.submit(view, frame);
	check(2, 0.5);

	// Without its component, the binding no longer reads or writes.
	var last = ShadedBox.box;
	var empty = new ShadedHost(null);
	ui.submit(empty, frame);
	ui.submit(empty, frame);
	Expect.that(!shade.hasFieldReaders(0), "a gone binding reads nothing");
	shade.value = 0.125;
	ui.submit(empty, frame);
	if (!verify) Expect.equal(shadeOf(last), 0.5);
	ui.dispose();
}

/** A style binding restyles its node in place, running no body for what it reads. */
@:test function styleBindingsRestyleInPlace():Void shadedScenario(false);

/** The frames a style binding edits in place equal full ones. */
@:test function styleBindingFramesMatchFullOnes():Void shadedScenario(true);

/** A component that, once built, writes what its binding reads from `afterBuild`, as a widget syncing its state does. */
@:access(haxeon.ui.core.ViewRoot) class SyncedBox implements View {
	public static var box:Null<RenderNode> = null;

	final shade:Signal<Float>;

	public function new(shade:Signal<Float>) this.shade = shade;

	public function scopeKey():Null<String> return "synced";

	public function inputsEqual(previous:View):Bool return previous is SyncedBox;

	public function body(context:BuildContext):ViewRoot {
		var node = context.createNode(context.rootId("synced-box"), LayoutVisualKind.Box);
		context.bindStyle(node, bound -> bound.value.background = Color.rgba(shade.value, 0.0, 0.0, 1.0));
		context.afterBuild(() -> shade.value = 0.9);
		box = node;
		return node;
	}
}

/** A write to what a binding reads, made once the build is laid out, shows in the frame being submitted. */
@:test function bindingWrittenAfterBuildShowsInTheSameFrame():Void {
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	var shade = new Signal(0.1);
	ui.submit(new ShadedHost(new SyncedBox(shade)), new LayoutFrame(400.0, 300.0));
	Expect.equal(shadeOf(SyncedBox.box), 0.9);
	ui.dispose();
}
