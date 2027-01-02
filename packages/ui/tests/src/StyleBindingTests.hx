import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleType;
import std.reactive.Signal;
import std.test.Expect;

/**
 * A component whose body reads `label` and binds its box's background to `shade` and its width to `wide`: what the
 * binding reads is the binding's, so a change to it runs no body.
 */
@:access(haxeon.ui.core.ViewRoot) struct ShadedBox implements Component implements Equatable {
	public static final Kind = new StyleType("shaded");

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

	public function kind():StyleType
		return Kind;

	public function equals(other:ShadedBox):Bool
		return true;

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

	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("host"), LayoutVisualKind.Box);
		if (child != null) root.add(child.build(context).node());
		return root;
	}
}

function shadeOf(node:Null<RenderNode>):Float return node == null ? -1.0 : node.style.background.red;

function widthOf(node:Null<RenderNode>):Float {
	if (node == null) return -1.0;
	return node.style.width.value;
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

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** A style binding restyles its node in place, running no body for what it reads. */
@:test function styleBindingsRestyleInPlace():Void shadedScenario(false);
#end

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/** The frames a style binding edits in place equal full ones. */
@:test function styleBindingFramesMatchFullOnes():Void shadedScenario(true);
#end

/** A component that, once built, writes what its binding reads from `afterBuild`, as a widget syncing its state does. */
@:access(haxeon.ui.core.ViewRoot) struct SyncedBox implements Component implements Equatable {
	public static final Kind = new StyleType("synced");

	public static var box:Null<RenderNode> = null;

	final shade:Signal<Float>;

	public function new(shade:Signal<Float>) this.shade = shade;

	public function kind():StyleType
		return Kind;

	public function equals(other:SyncedBox):Bool
		return true;

	public function body(context:BuildContext):ViewRoot {
		var node = context.createNode(context.rootId("synced-box"), LayoutVisualKind.Box);
		context.bindStyle(node, bound -> bound.value.background = Color.rgba(shade.value, 0.0, 0.0, 1.0));
		context.afterBuild(() -> shade.value = 0.9);
		box = node;
		return node;
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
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
#end

/** A component whose binding styles its own root, which its caller sizes through a modifier. */
@:access(haxeon.ui.core.ViewRoot) struct BoundRoot implements Component implements Equatable {
	public static final Kind = new StyleType("bound-root");

	public static var root:Null<RenderNode> = null;

	final shade:Signal<Float>;

	public function new(shade:Signal<Float>) this.shade = shade;

	public function kind():StyleType
		return Kind;

	public function equals(other:BoundRoot):Bool
		return true;

	public function body(context:BuildContext):ViewRoot {
		var node = context.createNode(context.rootId("bound-root"), LayoutVisualKind.Box);
		context.bindStyle(node, bound -> bound.value.background = Color.rgba(shade.value, 0.0, 0.0, 1.0));
		root = node;
		return node;
	}
}

/** Builds `BoundRoot` with a modifier that gives it a fixed width. */
@:access(haxeon.ui.core.ViewRoot) class BoundRootHost implements View {
	final shade:Signal<Float>;

	public function new(shade:Signal<Float>) this.shade = shade;

	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("bound-root-host"), LayoutVisualKind.Box);
		var modifier = new RootModifier();
		modifier.width = LayoutAxis.fixed(123.0);
		root.add(context.build(new BoundRoot(shade), modifier).node());
		return root;
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
 * A binding on a component's root restyles it under its caller's modifier: the modifier's width stays, and the change is
 * the body's own, not a caller's edit of the root.
 */
@:test function bindingOnAComponentRootKeepsTheCallersModifier():Void {
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	ui.buildContext.checkComponentRoots = true;
	var shade = new Signal(0.25);
	var view = new BoundRootHost(shade);
	var frame = new LayoutFrame(400.0, 300.0);
	ui.submit(view, frame);
	Expect.equal(widthOf(BoundRoot.root), 123.0);
	shade.value = 0.75;
	ui.submit(view, frame);
	Expect.equal(shadeOf(BoundRoot.root), 0.75);
	Expect.equal(widthOf(BoundRoot.root), 123.0);
	ui.submit(view, frame);
	ui.dispose();
}
#end

/**
 * A box, shown when `shown` is set, whose binding follows what its pointer-enter handler writes, as the scrollbar's
 * track does.
 */
@:access(haxeon.ui.core.ViewRoot) class HoverShadedHost implements View {
	public static var box:Null<RenderNode> = null;

	final shown:Signal<Bool>;
	final hovered:Signal<Bool>;

	public function new(shown:Signal<Bool>, hovered:Signal<Bool>) {
		this.shown = shown;
		this.hovered = hovered;
	}

	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("hover-host"), LayoutVisualKind.Box);
		if (!shown.value) return root;
		var style = new LayoutStyle();
		style.height = LayoutAxis.fixed(50.0);
		var node = context.createNode(context.id("hover-box"), LayoutVisualKind.Box, style);
		node.on(UiEventKind.HoverEnter, _ -> hovered.value = true);
		context.bindStyle(node, bound -> bound.value.width = LayoutAxis.fixed(hovered.value ? 60.0 : 50.0));
		root.add(node);
		box = node;
		return root;
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
 * A node a frame puts under a resting pointer gets its hover enter once the frame is laid out; what the handler writes
 * for a binding to read settles before the frame is painted, so the frame shows it and equals a full build.
 */
@:test function bindingReadWrittenOnceLaidOutShowsInTheSameFrame():Void {
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	ui.verifyRetentionEvery = 1;
	var mismatches:Array<String> = [];
	ui.onRetentionMismatch = difference -> mismatches.push(difference);
	var shown = new Signal(false), hovered = new Signal(false);
	var view = new HoverShadedHost(shown, hovered);
	var frame = new LayoutFrame(400.0, 300.0);
	ui.submit(view, frame);
	ui.pointerMove(10.0, 10.0);
	shown.value = true;
	ui.submit(view, frame);
	Expect.that(hovered.value, "the box under the pointer was entered");
	Expect.equal(widthOf(HoverShadedHost.box), 60.0);
	ui.submit(view, frame);
	Expect.equal(mismatches.join("\n"), "");
	ui.dispose();
}

/** A view that binds style and semantics label directly on a child's `ViewRoot` without touching `ViewRoot.node`. */
private class BoundChildView implements View {
	final shade:Signal<Float>;
	final title:Signal<String>;

	public function new(shade:Signal<Float>, title:Signal<String>) {
		this.shade = shade;
		this.title = title;
	}

	public function build(context:BuildContext):ViewRoot {
		var child = context.createNode(context.rootId("child"), LayoutVisualKind.Box);
		child.semantics = Semantics(AccessibilityRole.Button, "initial");
		var result:ViewRoot = child;
		context.bindStyle(result, bound -> bound.value.background = Color.rgba(shade.value, 0.0, 0.0, 1.0));
		context.bindSemanticsLabel(result, () -> title.value);
		return result;
	}
}

@:test function viewRootBindingsUpdateStyleAndSemanticsLabel():Void {
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	var shade = new Signal(0.25), title = new Signal("Add A001");
	var view = new BoundChildView(shade, title);
	var frame = new LayoutFrame(200.0, 100.0);
	var root = ui.submit(view, frame);
	Expect.equal(root.style.background.red, 0.25);
	Expect.equal(root.semantics?.label ?? "", "Add A001");
	shade.value = 0.75;
	title.value = "Add B002";
	root = ui.submit(view, frame);
	Expect.equal(root.style.background.red, 0.75);
	Expect.equal(root.semantics?.label ?? "", "Add B002");
	ui.dispose();
}
#end
