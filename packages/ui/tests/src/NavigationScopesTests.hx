import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.navigation.BottomSheet;
import haxeon.ui.widgets.navigation.NavigationController;
import haxeon.ui.widgets.navigation.NavigationStack;
import std.test.Expect;

private class Screen implements View {
	final name:String;

	public function new(name:String) this.name = name;

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(40), height = LayoutAxis.fixed(40)};
		var node = context.createNode(context.rootId(name), LayoutVisualKind.Box, style);
		node.styleType = "screen-" + name;
		return node;
	}
}

/** A screen's own state: made once per mount. */
class ScreenNotes implements Observable {
	public static var made = 0;
	public static var last:Null<ScreenNotes> = null;
	public var draft:String = "";

	public function new() {
		made++;
		last = this;
	}
}

/** A screen with state of its own, as a form with a draft. */
@:access(haxeon.ui.core.ViewRoot) struct NotesScreen implements Stateful<ScreenNotes> implements Equatable {
	public static final Kind = new StyleType("notes-screen");

	public final name:String;

	public function new(name:String)
		this.name = name;

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):ScreenNotes
		return new ScreenNotes();

	public function body(context:BuildContext, notes:ScreenNotes):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(40), height = LayoutAxis.fixed(40)};
		var node = context.createNode(context.rootId(name), LayoutVisualKind.Box, style);
		node.styleType = "screen-" + name + ":" + notes.draft;
		return node;
	}
}

/** Sheet and stack motion reruns only the widget's own scope, and each frame matches a fresh build. */
class NavigationScopesMain {
	static function find(root:RenderNode, type:String):Null<RenderNode> {
		var found:Null<RenderNode> = null;
		root.walk(node -> if (found == null && node.styleType == type) found = node);
		return found;
	}

	static function panelY(ui:UiContext):Float {
		var root = ui.root;
		var panel = root == null ? null : find(root, "bottom-sheet-panel");
		if (panel == null) return -1.0;
		var transform = panel.style.transform;
		return transform == null ? 0.0 : transform.ty;
	}


	public static function navigationScopeMotion():Void {
		var ui = new UiContext(LayoutSession.create());
		ui.verifyRetentionEvery = 1;
		var frame = new LayoutFrame(300, 400);
		var builds = 0;
		var dismissed = 0;
		var sheet:View = new BottomSheet("", new Screen("body"), () -> dismissed++);
		function buildSheet():View {
			builds++;
			return sheet;
		}
		ui.submit(new KeyedRoot("sheet", buildSheet), frame);
		var start = panelY(ui);
		if (start <= 0.0) return Expect.fail("check 1");
		var outer = builds;
		frame.deltaSeconds = 0.05;
		for (_ in 0...20) ui.submit(new KeyedRoot("sheet", buildSheet), frame);
		if (panelY(ui) != 0.0) return Expect.fail("check 2");
		// Verification builds again every frame; the animation itself needs no outer build.
		if (builds - outer > 20) return Expect.fail("check 3");
		if (dismissed != 0) return Expect.fail("check 4");

		var controller = new NavigationController({id: "home", build: () -> new Screen("home")});
		var stack:View = new NavigationStack(controller);
		function buildStack():View return stack;
		frame.deltaSeconds = 0.0;
		ui.submit(new KeyedRoot("stack", buildStack), frame);
		var root = ui.root;
		if (root == null || find(root, "screen-home") == null) return Expect.fail("check 5");
		// The controller is observable: the push reruns the stack without a new outer build.
		controller.push({id: "detail", build: () -> new Screen("detail")});
		ui.submit(new KeyedRoot("stack", buildStack), frame);
		root = ui.root;
		if (root == null || find(root, "screen-detail") == null
			|| find(root, "screen-home") == null) return Expect.fail("check 6");
		frame.deltaSeconds = 0.05;
		for (_ in 0...20) ui.submit(new KeyedRoot("stack", buildStack), frame);
		root = ui.root;
		if (controller.transitionKind != 0) return Expect.fail("check 7");
		if (root == null || find(root, "screen-detail") == null
			|| find(root, "screen-home") != null) return Expect.fail("check 8");
		ui.dispose();
	}


	/** A screen below the top stays mounted: popped back to, it has the state it was left with. */
	public static function screensBelowTheTopKeepTheirState():Void {
		ScreenNotes.made = 0;
		var ui = new UiContext(LayoutSession.create());
		ui.verifyRetentionEvery = 1;
		var frame = new LayoutFrame(300, 400);
		var controller = new NavigationController({id: "home", build: () -> new NotesScreen("home")});
		var stack:View = new NavigationStack(controller);
		function build():View return stack;
		ui.submit(new KeyedRoot("stack", build), frame);
		var root = ui.root;
		if (root == null || find(root, "screen-home:") == null) return Expect.fail("the home screen is not shown");
		var notes = ScreenNotes.last;
		if (notes == null) return Expect.fail("the home screen has no state");
		notes.draft = "kept";
		ui.submit(new KeyedRoot("stack", build), frame);
		controller.push({id: "detail", build: () -> new NotesScreen("detail")});
		frame.deltaSeconds = 0.05;
		for (_ in 0...20) ui.submit(new KeyedRoot("stack", build), frame);
		if (controller.pop() != true) return Expect.fail("the stack did not pop");
		for (_ in 0...20) ui.submit(new KeyedRoot("stack", build), frame);
		root = ui.root;
		if (root == null || find(root, "screen-home:kept") == null)
			return Expect.fail("the home screen lost its draft below the top");
		// The detail screen popped off is gone; pushed again, it starts afresh.
		var before = ScreenNotes.made;
		controller.push({id: "detail", build: () -> new NotesScreen("detail")});
		for (_ in 0...20) ui.submit(new KeyedRoot("stack", build), frame);
		if (ScreenNotes.made == before) return Expect.fail("a screen pushed again kept the state of the one popped");
		ui.dispose();
	}

	/** A sheet dismissed and opened again under the same key slides in from the bottom again. */
	public static function reopenedSheetSlidesIn():Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(300, 400);
		var open = true;
		var sheet:View = new BottomSheet("", new Screen("body"), () -> open = false);
		function build():View return open ? sheet : new Screen("closed");
		ui.submit(new KeyedRoot("open", build), frame);
		var start = panelY(ui);
		if (start <= 0.0) return Expect.fail('the first open starts at ${start}');
		frame.deltaSeconds = 0.05;
		for (_ in 0...20) ui.submit(new KeyedRoot("open", build), frame);
		if (panelY(ui) != 0.0) return Expect.fail('the first open settles at ${panelY(ui)}');

		open = false;
		frame.deltaSeconds = 0.0;
		ui.submit(new KeyedRoot("closed", build), frame);
		if (panelY(ui) != -1.0) return Expect.fail("the closed sheet is still shown");

		open = true;
		ui.submit(new KeyedRoot("reopened", build), frame);
		var reopened = panelY(ui);
		if (reopened != start)
			return Expect.fail('the reopened sheet starts at ${reopened}, the first open at ${start}');
		ui.dispose();
	}

	/** A live patch during the sheet's slide cancels the animation; the sheet's next scope resumes it from where it was. */
	public static function liveReleaseMidSlideResumes():Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(300, 400);
		var sheet:View = new BottomSheet("", new Screen("body"), () -> {});
		function build():View return sheet;
		ui.submit(new KeyedRoot("sheet", build), frame);
		frame.deltaSeconds = 0.05;
		for (_ in 0...2) ui.submit(new KeyedRoot("sheet", build), frame);
		var midway = panelY(ui);
		if (midway <= 0.0) return Expect.fail('the sheet is not sliding: ${midway}');
		ui.releaseRetained();
		frame.deltaSeconds = 0.0;
		ui.submit(new KeyedRoot("sheet", build), frame);
		var resumed = panelY(ui);
		if (resumed != midway)
			return Expect.fail('the patched sheet starts at ${resumed}, not where it was, ${midway}');
		frame.deltaSeconds = 0.05;
		for (_ in 0...20) ui.submit(new KeyedRoot("sheet", build), frame);
		if (panelY(ui) != 0.0) return Expect.fail('the patched sheet settles at ${panelY(ui)}');
		ui.dispose();
	}

	/** A stack given another style id while a push slides restyles at once, its slide kept. */
	public static function restyledMidSlide():Void {
		var ui = new UiContext(LayoutSession.create());
		var frame = new LayoutFrame(300, 400);
		var controller = new NavigationController({id: "home", build: () -> new Screen("home")});
		var styleId = "first";
		function build():View return new NavigationStack(controller, styleId:);
		ui.submit(new KeyedRoot("stack", build), frame);
		controller.push({id: "detail", build: () -> new Screen("detail")});
		frame.deltaSeconds = 0.05;
		for (_ in 0...2) ui.submit(new KeyedRoot("stack", build), frame);
		if (controller.transitionKind == 0) return Expect.fail("the push is not sliding");
		styleId = "second";
		ui.submit(new KeyedRoot("restyled", build), frame);
		var restyled = false;
		var root = ui.root;
		if (root != null) root.walk(node -> if (node.styleId == "second") restyled = true);
		if (!restyled) return Expect.fail("the sliding stack kept its old style id");
		ui.dispose();
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function navigationScopeMotion():Void
	NavigationScopesMain.navigationScopeMotion();

@:test function screensBelowTheTopKeepTheirState():Void
	NavigationScopesMain.screensBelowTheTopKeepTheirState();

@:test function reopenedSheetSlidesIn():Void
	NavigationScopesMain.reopenedSheetSlidesIn();

@:test function liveReleaseMidSlideResumes():Void
	NavigationScopesMain.liveReleaseMidSlideResumes();

@:test function restyledMidSlide():Void
	NavigationScopesMain.restyledMidSlide();
#end
