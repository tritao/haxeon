import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspace;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.text.Text;

class DockVariantRootMain {
	public static function dockVariantRoot():Void {
		var fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		var session = LayoutSession.create();
		var ui = new UiContext(session, fonts);
		if (!run(ui)) throw new Exception("Dock variant final model callback mismatch");
		ui.dispose();
		session.dispose();
		fonts.dispose();
	}
	public static function run(uiContext:UiContext):Bool {
		var model = new DockWorkspaceModel();
		for (id in ["pane-a", "pane-b"]) model.register(new DockPanelDescriptor(id, id));
		model.setRoot(DockNode.Tabs(["pane-a", "pane-b"], "pane-a"));
		var workspace = new DockWorkspace(model,
			[
				DockPanelContent.observing("pane-a", _ -> new Text("A content")),
				DockPanelContent.observing("pane-b", _ -> new Text("B content"))
			]);
		var frame = new LayoutFrame(640.0, 480.0);
		function tabs(root:RenderNode):Null<RenderNode> {
			var found:Null<RenderNode> = null;
			root.walk(node -> {
				if (node.styleType == "tabs") found = node;
			});
			return found;
		}
		function hasText(root:RenderNode, value:String):Bool {
			var found = false;
			root.walk(node -> {
				if (node.text == value) found = true;
			});
			return found;
		}
		function clickTab(root:RenderNode, label:String):Bool {
			var target:Null<RenderNode> = null;
			root.walk(node -> {
				if (node.semantics != null
					&& node.semantics.role == AccessibilityRole.Tab && node.semantics.label == label) {
					target = node;
				}
			});
			if (target == null) throw new Exception("Dock variant stage 1");
			var bounds = target.globalBounds();
			uiContext.pointerDown(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
			uiContext.pointerUp(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
			return true;
		}
		var first = uiContext.submit(workspace, frame), firstTabs = tabs(first);
		var originalNative:Array<RenderNode> = [];
		var originalParents:Array<Null<RenderNode>> = [];
		// The panes' scopes, not the workspace's own: a tab click changes its model, so its scope is replaced (its mount
		// state is kept), while the pane it caches must stay as it was.
		first.walk(node -> {
			if (node != first && node.scopeOwner() != null) {
				originalNative.push(node);
				originalParents.push(node.parent);
			}
		});
		if (firstTabs == null || !hasText(first, "A content")
			|| !clickTab(first, "pane-b")) {
			throw new Exception("Dock variant stage 2");
		}
		var second = uiContext.submit(workspace, frame);
		for (index in 0...originalNative.length) {
			var node = originalNative[index];
			var owner = node.scopeOwner();
			if (owner == null
				|| owner.disposed) {
				throw new Exception("Cached pane native owner disposed by another variant");
			}
			var current = uiContext.buildContext.currentRoot(node);
			var parent = originalParents[index];
			if (parent != null) parent = uiContext.buildContext.currentRoot(parent);
			if (current.parent != parent) throw new Exception("Cached native root redirected into a different pane");
		}
		if (!hasText(second, "B content") || !clickTab(second, "pane-a")) throw new Exception("Dock variant stage 3");
		var returned = uiContext.submit(workspace, frame);
		if (tabs(returned) != firstTabs || !hasText(returned, "A content")) throw new Exception("Dock variant stage 4");
		if (firstTabs.scopeOwner() == null) throw new Exception("Dock variant stage 5");
		uiContext.submit(workspace, frame);
		if (uiContext.verifyRetention(frame) != null) throw new Exception("Dock variant stage 6");
		// Moving retained panel content away invalidates any hidden pane that used its former parent.
		model.setRoot(DockNode.Split(DockSplitAxis.Horizontal, 0.5, DockNode.Panel("pane-a"),
			DockNode.Panel("pane-b")));
		uiContext.submit(workspace, frame);
		model.setRoot(DockNode.Tabs(["pane-a", "pane-b"], "pane-a"));
		var moved = uiContext.submit(workspace, frame);
		var movedText = hasText(moved, "A content");
		var movedDiff = uiContext.verifyRetention(frame);
		if (!movedText || movedDiff != null) {
			throw new Exception("Dock variant stage 7: "
				+ (movedText ? movedDiff : "the panel content is missing"));
		}
		// Matching panel names and revisions do not make callbacks from another model interchangeable.
		var replacement = new DockWorkspaceModel();
		for (id in ["pane-a", "pane-b"]) replacement.register(new DockPanelDescriptor(id, id));
		replacement.setRoot(DockNode.Tabs(["pane-a", "pane-b"], "pane-a"));
		var replacementWorkspace = new DockWorkspace(replacement,
			[
				DockPanelContent.observing("pane-a", _ -> new Text("replacement A")),
				DockPanelContent.observing("pane-b", _ -> new Text("replacement B"))
			]);
		var replacementRoot = uiContext.submit(replacementWorkspace, frame), target:Null<RenderNode> = null;
		replacementRoot.walk(node -> {
			if (node.semantics != null
				&& node.semantics.role == AccessibilityRole.Tab && node.semantics.label == "pane-b") {
				target = node;
			}
		});
		if (!hasText(replacementRoot, "replacement A") || target == null) throw new Exception("Dock variant stage 8");
		var bounds = target.globalBounds();
		uiContext.pointerDown(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
		uiContext.pointerUp(bounds.x + bounds.width * 0.5, bounds.y + bounds.height * 0.5, 0);
		return replacement.activePanelId == "pane-b" && model.activePanelId == "pane-a";
	}

}

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
@:test function dockVariantRoot():Void
	DockVariantRootMain.dockVariantRoot();
#end
