import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleState;
import std.reactive.Signal;
import std.test.Expect;

/** A box with a focusable node built without a style, which reads `label` so that it can be built again. */
@:access(haxeon.ui.core.ViewRoot) class PlainFocusable implements View {
	public static var node:Null<RenderNode> = null;

	final label:Signal<Int>;

	public function new(label:Signal<Int>) this.label = label;

	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("plain-root"), LayoutVisualKind.Box);
		label.value;
		var focusable = context.createNode(context.id("plain-focusable"), LayoutVisualKind.Box);
		focusable.focusable = true;
		root.add(focusable);
		node = focusable;
		return root;
	}
}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
/**
 * Routing gives a node its routed states whether or not it is styled, and a node built anew starts from them: a focused
 * node built again stays focused, and equals a full build of it.
 */
@:test function unstyledNodeBuiltAgainKeepsItsRoutedStates():Void {
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	ui.verifyRetentionEvery = 1;
	var mismatches:Array<String> = [];
	ui.onRetentionMismatch = difference -> mismatches.push(difference);
	var label = new Signal(0);
	var view = new PlainFocusable(label);
	var frame = new LayoutFrame(400.0, 300.0);
	ui.submit(view, frame);
	var focused = PlainFocusable.node;
	Expect.that(focused != null && ui.focusWidget(focused.id), "the plain node takes focus");
	ui.submit(view, frame);
	label.value = 1;
	ui.submit(view, frame);
	var built = PlainFocusable.node;
	Expect.that(built != null && built.states.contains(StyleState.Focused), "the node built again is focused");
	Expect.equal(mismatches.join("\n"), "");
	ui.dispose();
}
#end
