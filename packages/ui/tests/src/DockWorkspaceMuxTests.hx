import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiContext;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockNode.DockDropZone;
import haxeon.ui.docking.DockNode.DockPanelDescriptor;
import haxeon.ui.docking.DockNode.DockSplitAxis;
import haxeon.ui.docking.DockWorkspace;
import haxeon.ui.docking.DockWorkspace.DockPanelContent;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

#if !wasm
@:test function dockWorkspaceMuxOperations():Void {
	var model = new DockWorkspaceModel();
	model.register(new DockPanelDescriptor("a", "Panel A"));
	model.register(new DockPanelDescriptor("b", "Panel B"));
	model.register(new DockPanelDescriptor("c", "Panel C"));
	model.register(new DockPanelDescriptor("d", "Panel D"));
	model.setDefaultLayout(DockNode.Split(DockSplitAxis.Horizontal, 0.2, DockNode.Panel("a"),
		DockNode.Split(DockSplitAxis.Horizontal, 0.25, DockNode.Panel("b"), DockNode.Panel("c"))));

	// Equalize balances a 3-pane horizontal chain to exact 1/3, 1/3, 1/3 shares.
	Expect.that(model.equalize(), "equalize should rebalance uneven splits");
	switch (model.root) {
		case Split(Horizontal, r1, Panel("a"), Split(Horizontal, r2, Panel("b"), Panel("c"))):
			Expect.that((r1 - (1.0 / 3.0)).abs() < 0.001, 'expected outer ratio ~1/3, got $r1');
			Expect.that((r2 - 0.5).abs() < 0.001, 'expected inner ratio ~1/2, got $r2');
		default:
			throw new Exception("unexpected tree after equalize: " + model.root);
	}
	Expect.that(!model.equalize(), "second equalize on already balanced tree should return false");

	// Filtered equalize preserves excluded outer panels while balancing matching interior splits.
	model.setSplitRatio([], 0.22);
	model.setSplitRatio([1], 0.8);
	Expect.that(model.equalize(id -> id != "a"), "filtered equalize should rebalance interior split");
	switch (model.root) {
		case Split(Horizontal, r1, Panel("a"), Split(Horizontal, r2, Panel("b"), Panel("c"))):
			Expect.that((r1 - 0.22).abs() < 0.001, 'expected preserved outer ratio 0.22, got $r1');
			Expect.that((r2 - 0.5).abs() < 0.001, 'expected equalized inner ratio 0.5, got $r2');
		default:
			throw new Exception("unexpected tree after filtered equalize: " + model.root);
	}
	model.equalize();

	// Swap exchanges two panels in place without altering split structure.
	Expect.that(model.swap("a", "c"), "swap should exchange open panels");
	Expect.equal(model.root.panelIds().join(","), "c,b,a");

	// dockOuter wraps the entire remaining layout on the requested edge.
	Expect.that(model.dockOuter("d", DockDropZone.Bottom), "dockOuter should dock new panel at bottom");
	switch (model.root) {
		case Split(Vertical, ratio, _, Panel("d")):
			Expect.that((ratio - 0.75).abs() < 0.001, 'expected bottom outer ratio 0.75, got $ratio');
		default:
			throw new Exception("unexpected tree after dockOuter: " + model.root);
	}
	Expect.that(model.dockOuter("d", DockDropZone.Left), "dockOuter should move open panel to outer left");
	switch (model.root) {
		case Split(Horizontal, ratio, Panel("d"), _):
			Expect.that((ratio - 0.25).abs() < 0.001, 'expected left outer ratio 0.25, got $ratio');
		default:
			throw new Exception("unexpected tree after dockOuter left: " + model.root);
	}

	// subtreeFor and zoomedPanel render only the zoomed pane while keeping the full tree in the model.
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	var contents = [
		new DockPanelContent("a", _ -> new Text("Content A")),
		new DockPanelContent("b", _ -> new Text("Content B")),
		new DockPanelContent("c", _ -> new Text("Content C")),
		new DockPanelContent("d", _ -> new Text("Content D"))
	];
	var zoomed = new DockWorkspace(model, contents, zoomedPanel: "b");
	var root = ui.submit(zoomed, new LayoutFrame(800.0, 600.0));
	var sawB = false, sawA = false;
	root.walk(node -> {
		if (node.text == "Content B") sawB = true;
		if (node.text == "Content A") sawA = true;
	});
	Expect.that(sawB && !sawA, "zoomedPanel should show only the zoomed panel's content");
	Expect.equal(model.root.panelIds().length, 4);

	// Dragging a tab to the outer bottom edge docks it full-width at the bottom.
	var unzoomed = new DockWorkspace(model, contents);
	root = ui.submit(unzoomed, new LayoutFrame(800.0, 600.0));
	var tabD:Null<haxeon.ui.core.RenderNode> = null;
	root.walk(node -> {
		if (node.semantics != null && node.semantics.role == AccessibilityRole.Tab && node.semantics.label == "Panel D")
			tabD = node;
	});
	if (tabD == null) return Expect.fail("expected Panel D tab header");
	var bounds = tabD.globalBounds();
	ui.pointerDown(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
	ui.pointerMove(400.0, 595.0);
	var state = @:privateAccess ui.buildContext.mountStateOf(root, haxeon.ui.docking.DockWorkspace.DockWorkspaceState);
	var preview = state == null ? null : @:privateAccess state.interaction.preview;
	Expect.that(preview != null && preview.outer && preview.zone == DockDropZone.Bottom,
		"dragging near workspace bottom edge should preview outer bottom dock");
	ui.pointerUp(400.0, 595.0, 0);
	switch (model.root) {
		case Split(Vertical, _, _, Panel("d")):
		default:
			throw new Exception("expected Panel D docked at outer bottom, got " + model.root);
	}
}
#end
