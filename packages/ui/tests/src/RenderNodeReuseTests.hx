import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.RenderNode.TextTruncation;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;
#if !wasm
import haxeon.platform.app.Runtime;
#end

private struct SwappableLeaf implements Component implements Equatable {
	public static final Kind = StyleType("swappable-leaf");

	final label:String;
	final asBox:Bool;

	public function new(label:String, asBox:Bool) {
		this.label = label;
		this.asBox = asBox;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot {
		var id = context.rootId("leaf");
		if (asBox) {
			var box = context.createNode(id, LayoutVisualKind.Box);
			box.add(context.createNode(context.id("child"), LayoutVisualKind.Box));
			return box;
		}
		var node = context.createNode(id, LayoutVisualKind.Text);
		node.text = label;
		node.textColor = Color.rgba(0.2, 0.4, 0.8, 1.0);
		node.truncation = TextTruncation.End;
		node.styleId = "custom-id";
		node.tabIndex = 7;
		node.focusable = true;
		node.semantics = Semantics(AccessibilityRole.Text, label);
		node.on(UiEventKind.Click, _ -> {});
		return node;
	}
}

private struct KeepAliveSwitcher implements Component implements Equatable {
	public static final Kind = StyleType("keep-alive-switcher");

	final showFirst:Bool;
	final generation:Int;

	public function new(showFirst:Bool, generation:Int) {
		this.showFirst = showFirst;
		this.generation = generation;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("switcher"), LayoutVisualKind.Box);
		if (showFirst) {
			context.keepAliveAt(Key("second"), SwappableLeaf.Kind);
			root.add(context.buildKeyed(Key("first"), SwappableLeaf("first", false)));
		} else {
			context.keepAliveAt(Key("first"), SwappableLeaf.Kind);
			root.add(context.buildKeyed(Key("second"), SwappableLeaf('second-$generation', false)));
		}
		return root;
	}
}

/**
 * Recycling a RenderNode and its lazy text/extras/children/handlers bags must wipe every field cleanly, never carry
 * stale state across reuses, and drain all pools on `releaseRetained`.
 */
@:test
@:access(haxeon.ui.core.BuildContext)
@:access(haxeon.ui.core.RenderNode)
function renderNodeResetAndPoolDrainLeaveZeroStaleState():Void {
	var store = StateStore();
	var context = BuildContext(store);
	context.beginFrame();
	var original = context.createNode(context.id("rich"), LayoutVisualKind.Text);
	original.text = "hello";
	original.textColor = Color.rgba(0.9, 0.1, 0.2, 1.0);
	original.truncation = TextTruncation.Middle;
	original.styleId = "rich-id";
	original.commandScope = "editor";
	original.tabIndex = 4;
	original.focusable = true;
	original.focusTrap = true;
	original.enabled = false;
	original.hitTestBehavior = HitTestBehavior.None;
	original.semantics = Semantics(AccessibilityRole.Button, "Rich");
	original.on(UiEventKind.Click, _ -> {});
	original.add(context.createNode(context.id("nested"), LayoutVisualKind.Box));
	store.endFrame();

	// Recycle `original` directly through `resetForPool` and re-acquire it as a plain Box.
	original.resetForPool(context);
	context.spareNodes.push(original);
	Expect.equal(context.spareTextData.length, 1);
	Expect.equal(context.spareExtras.length, 1);
	Expect.equal(context.spareChildren.length, 1);
	Expect.equal(context.spareHandlers.length, 1);
	Expect.equal(context.spareHandlerEntries.length, 1);

	context.beginFrame();
	var freshId = context.id("reused-box");
	var reused = context.createNode(freshId, LayoutVisualKind.Box);
	Expect.that(reused == original, "spare RenderNode is popped and reused");
	Expect.equal(reused.nodeId, freshId.value);
	Expect.equal(reused.visualKind, LayoutVisualKind.Box);
	Expect.equal(reused.text, "");
	Expect.equal(reused.truncation, TextTruncation.None);
	Expect.that(reused.textColor == RenderNode.DefaultTextColor, "default text color restored");
	Expect.that(reused.styleId == null, "stale styleId cleared");
	Expect.that(reused.commandScope == null, "stale commandScope cleared");
	Expect.equal(reused.tabIndex, 0);
	Expect.that(!reused.focusable && !reused.focusTrap && reused.enabled, "flags reset to defaults");
	Expect.equal(reused.hitTestBehavior, HitTestBehavior.Auto);
	Expect.that(reused.hitSelf && reused.hitChildren, "hit flags reset");
	Expect.that(reused.semantics == null, "stale semantics cleared");
	Expect.equal(reused.children.length, 0);
	Expect.equal(reused.handlerCount(), 0);
	// Acquire text/extras/children/handlers bags again and verify every pooled bag is clean.
	reused.text = "clean";
	Expect.equal(context.spareTextData.length, 0);
	Expect.equal(reused.truncation, TextTruncation.None);
	reused.styleId = "fresh-id";
	Expect.equal(context.spareExtras.length, 0);
	Expect.equal(reused.tabIndex, 0);
	Expect.that(reused.commandScope == null, "reused RenderNodeExtras has clean commandScope");
	store.endFrame();

	// `releaseRetained` must drain every pool so zero nodes or bags remain reachable.
	reused.resetForPool(context);
	context.spareNodes.push(reused);
	context.releaseRetained();
	Expect.equal(context.quarantineNodes.length, 0);
	Expect.equal(context.pendingSuperseded.length, 0);
	Expect.equal(context.spareNodes.length, 0);
	Expect.equal(context.spareTextData.length, 0);
	Expect.equal(context.spareExtras.length, 0);
	Expect.equal(context.spareChildren.length, 0);
	Expect.equal(context.spareHandlers.length, 0);
	Expect.equal(context.spareHandlerEntries.length, 0);

	context.dispose();
	store.dispose();
}

/** `Text` value equality treats null and default `LayoutStyle` identically while keeping styled variants distinct. */
@:test function compactTextStyleEquality():Void {
	var implicitDefault = Text("Label");
	var explicitDefault = Text("Label", LayoutStyle());
	var customStyle = LayoutStyle {padding = Insets(4.0, 2.0, 4.0, 2.0)};
	var styledA = Text("Label", customStyle);
	var styledB = Text("Label", LayoutStyle {padding = Insets(4.0, 2.0, 4.0, 2.0)});
	var different = Text("Label", LayoutStyle {width = LayoutAxis.fixed(80.0)});

	Expect.that(implicitDefault == explicitDefault, "null style equals default LayoutStyle");
	Expect.that(styledA == styledB, "equal non-default styles compare equal");
	Expect.that(implicitDefault != styledA, "default style differs from custom style");
	Expect.that(styledA != different, "distinct custom styles compare unequal");
	Expect.that(styledA.layoutStyle() == customStyle, "layoutStyle exposes the stored style");
}

#if !wasm
/**
 * Multi-frame UI submission recycles superseded RenderNodes and per-scope ScopeRootNodes without aliasing live
 * frames, corrupting hidden `keepAlive` subtrees, or leaking nodes after `releaseRetained`.
 */
@:test
@:access(haxeon.ui.core.BuildContext)
@:access(haxeon.ui.core.ComponentScope)
@:access(haxeon.ui.core.RenderNode)
function multiFrameReusePreservesKeepAliveAndDrainsOnRelease():Void {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	var ui = UiContext(null, fonts);
	var frame = LayoutFrame(320.0, 200.0);

	// 1. Consecutive submits must never alias Frame 1 and Frame 2, and Frame 1 stays intact right after Frame 2.
	var first = ui.submit(SwappableLeaf("alpha", false), frame);
	var second = ui.submit(SwappableLeaf("beta", false), frame);
	Expect.that(first != second, "consecutive frames never alias the same ScopeRootNode");
	Expect.equal(first.text, "alpha");
	Expect.equal(second.text, "beta");

	// 2. Frame 3 drains Frame 1's quarantine and reuses the ScopeRootNode on its exact `(owner, id)` cleanly.
	var third = ui.submit(SwappableLeaf("gamma", true), frame);
	Expect.that(third == first, "Frame 3 reuses the scope's wiped ScopeRootNode");
	Expect.equal(third.id.value, first.id.value);
	Expect.equal(third.visualKind, LayoutVisualKind.Box);
	Expect.equal(third.text, "");
	Expect.equal(third.handlerCount(), 0);
	Expect.equal(third.children.length, 1);

	// 3. Hidden `keepAlive` subtrees must NEVER be recycled while hidden across multiple frames.
	var keptRoot = ui.submit(KeepAliveSwitcher(true, 0), frame);
	var firstChild = keptRoot.children[0];
	Expect.equal(firstChild.text, "first");
	for (step in 1...5) {
		ui.submit(KeepAliveSwitcher(false, step), frame);
	}
	var restoredRoot = ui.submit(KeepAliveSwitcher(true, 5), frame);
	Expect.that(restoredRoot.children[0] == firstChild, "kept-alive subtree root survived intact across frames");
	Expect.equal(restoredRoot.children[0].text, "first");

	// 4. Releasing retained state drops every quarantined, pooled, and scope-spare node cleanly.
	ui.releaseRetained();
	var ctx = ui.buildContext;
	Expect.equal(ctx.quarantineNodes.length, 0);
	Expect.equal(ctx.pendingSuperseded.length, 0);
	Expect.equal(ctx.spareNodes.length, 0);
	Expect.equal(ctx.spareTextData.length, 0);
	Expect.equal(ctx.spareExtras.length, 0);
	Expect.equal(ctx.spareChildren.length, 0);
	Expect.equal(ctx.spareHandlers.length, 0);
	Expect.equal(ctx.spareHandlerEntries.length, 0);

	ui.dispose();
	fonts.dispose();
}
#end
