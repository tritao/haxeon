import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.Animation;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shortcut;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;

/** Two focusable boxes; the first runs `handler` when clicked, as the app's current code would install it. */
@:access(haxeon.ui.core.ViewRoot) private class ButtonsView implements View {
	public var handler:UiEvent->Void;
	public function new(@:escaping handler:UiEvent->Void) this.handler = handler;
	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(120);
		style.height = LayoutAxis.fixed(40);
		var root = new Column("buttons", [
			new KeyedView("first", new CanvasView("first", (_, _) -> {}, style, "First")),
			new KeyedView("second", new CanvasView("second", (_, _) -> {}, style, "Second"))
		]).build(context).node();
		for (child in root.children) child.focusable = true;
		root.children[0].on(UiEventKind.Click, handler);
		return root;
	}
}

/**
 * What a live host relies on from `UiContext.releaseRetained`: the context lets go of the tree and its handlers, input
 * between release and the next submit is harmless, and the next submit builds afresh with the handlers the code now
 * installs, keeping focus by ID.
 */
@:access(haxeon.ui.core.ViewRoot) class LiveUiHooksTests {
	static function check(value:Bool, message:String):Void if (!value) throw message;

	static function click(context:UiContext):Void {
		context.pointerMove(10, 10);
		context.pointerDown(10, 10, 0);
		context.pointerUp(10, 10, 0);
	}

	public static function checkLiveUiHooks():Void {
		var context = new UiContext();
		var oldClicks = 0, newClicks = 0, builds = 0;
		var view = new ButtonsView(_ -> oldClicks++);
		var build = function():View {
			builds++;
			return view;
		};
		var frame = new LayoutFrame(240, 160);
		var root = context.submit(new KeyedRoot("buttons", build), frame);
		var second = root.children[1].id;
		click(context);
		check(oldClicks == 1, "the first build's handler must run");
		check(context.focusWidget(second), "focus the second box");
		context.submit(new KeyedRoot("buttons", build), frame);
		check(builds == 1 || builds == 2, "a cached submit may reuse the tree");
		var buildsBeforeRelease = builds;
		var ticks = 0;
		var animHandle = context.animations.track(new StubAnimation(() -> ticks++));
		check(context.animations.activeCount == 1 && animHandle.active, "animation must be active before release");
		context.commands.register(new Command("live.test", "Live Test", () -> {}));
		context.commands.setShortcuts("live.test", [new Shortcut(UiKey.R, UiModifier.Control)]);

		context.releaseRetained();
		check(context.root == null, "release must drop the root");
		check(context.animations.activeCount == 0 && !animHandle.active, "release must cancel active animations");
		check(context.commands.get("live.test") != null, "release must preserve startup-registered commands");
		context.commands.clear();
		check(context.commands.get("live.test") == null, "commands.clear must drop registered commands");
		check(context.commands.hasCustomShortcuts("live.test"),
			"commands.clear must preserve custom shortcut bindings");
		check(context.inspect().length == 0, "release must leave no inspectable tree");
		check(context.events.hitTestPath(10, 10).length == 0, "release must leave nothing to hit");
		check(context.focus.focusedNode() == null, "release must drop the focus order's nodes");
		check(context.focus.focusedId != null && context.focus.focusedId.equals(second),
			"release must keep focus by ID");

		// Input between release and rebuild finds no target and must not reach the released handlers.
		click(context);
		context.scroll(10, 10, 0, 20);
		context.key("down", UiKey.Tab);
		context.key("up", UiKey.Tab);
		context.text("commit", "x");
		context.pointerLeave();
		check(oldClicks == 1, "a released handler must not run");
		check(context.focus.focusedId != null && context.focus.focusedId.equals(second),
			"input before rebuild must keep focus by ID");
		// A window blur and refocus before the rebuild hands the focus to the next submit.
		context.windowFocusLost();
		context.windowFocusGained();

		// The patched code installs a new handler; the same root must still build afresh.
		view.handler = _ -> newClicks++;
		root = context.submit(new KeyedRoot("buttons", build), frame);
		// It builds afresh, once: the focus it takes back by ID updates the focused node without running the root again.
		check(builds == buildsBeforeRelease + 1,
			'the submit after release must build afresh, once, not reuse the released tree: built ${builds - buildsBeforeRelease} times');
		check(context.root == root && root.children.length == 2, "the rebuilt tree must be the context's root");
		check(context.focus.focusedId != null && context.focus.focusedId.equals(second), "focus must come back by ID");
		click(context);
		check(newClicks == 1 && oldClicks == 1, "the rebuilt tree must run the new handler, not the old one");

		// Releasing twice, or releasing a context that never built, is harmless.
		context.releaseRetained();
		context.releaseRetained();
		var fresh = new UiContext();
		fresh.releaseRetained();
		check(fresh.root == null, "a context that never built has no root");
		context.dispose();
		fresh.dispose();
	}
}

private class StubAnimation implements Animation {
	final step:Void->Void;

	public function new(@:escaping step:Void->Void)
		this.step = step;

	public function advance(deltaSeconds:Float):Bool {
		step();
		return true;
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function liveUiHooks():Void
	LiveUiHooksTests.checkLiveUiHooks();
#end
