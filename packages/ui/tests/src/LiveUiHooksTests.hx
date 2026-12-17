import haxeon.ui.style.StyleEnvironment.ScrollbarVisibility;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Shortcut;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.widgets.CanvasView;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.ProgressBar;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;

/** Two focusable boxes; the first runs `handler` when clicked, as the app's current code would install it. */
@:access(haxeon.ui.core.ViewRoot) private class ButtonsView implements View {
	public var handler:UiEvent->Void;
	public function new(@:escaping handler:UiEvent->Void) this.handler = handler;
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(120), height = LayoutAxis.fixed(40)};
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
@:access(haxeon.ui.core.ViewRoot)
@:access(haxeon.ui.core.BuildContext)
@:access(haxeon.ui.core.StateStore)
@:access(haxeon.ui.style.StyleResolver)
@:access(haxeon.ui.widgets.controls.ProgressPainter)
class LiveUiHooksTests {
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
		context.key(UiEventKind.KeyDown, UiKey.Tab);
		context.key(UiEventKind.KeyUp, UiKey.Tab);
		context.text(UiEventKind.TextInput, "x");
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

	public static function checkRetainedAnimationsRecover():Void {
		// 1. StyleResolver transitions must snap to their target, drop closures, and remain animatable after release.
		var styleContext = new UiContext();
		var sheet = new StyleSheet("LiveTransition");
		sheet.rule(StyleSelector.widget(Button.WidgetType), [StyleValue.background(Color.rgba(0.0, 0.0, 0.0, 1.0))]);
		sheet.rule(StyleSelector.widget(Button.WidgetType).state(StyleState.Selected),
			[StyleValue.background(Color.rgba(1.0, 1.0, 1.0, 1.0))]);
		sheet.transition(StyleProperty.Background, 0.4, Easing.Linear);
		styleContext.setStyleSheet(sheet);
		var frame = new LayoutFrame(180, 80);
		frame.deltaSeconds = 0.0;
		var transitionView = new TransitionBoxView(false);
		var styleRoot = styleContext.submit(transitionView, frame);
		check(styleRoot.style.background.red == 0.0, "initial transition color must match unselected state");
		transitionView.selected = true;
		styleContext.submit(transitionView, frame);
		frame.deltaSeconds = 0.2;
		styleRoot = styleContext.submit(transitionView, frame);
		var midRed = styleRoot.style.background.red;
		check(midRed > 0.1 && midRed < 0.9, 'style transition must be in flight before release: red=$midRed');
		check(styleContext.animations.activeCount > 0, "style transition must be tracked before release");
		check(styleContext.buildContext.styleResolver.activeAnimations.keys().hasNext(),
			"style resolver must hold an active transition before release");

		styleContext.releaseRetained();
		check(styleContext.animations.activeCount == 0, "release must cancel style transition handles");
		check(!styleContext.buildContext.styleResolver.activeAnimations.keys().hasNext(),
			"release must drop active style transition closures");

		frame.deltaSeconds = 0.0;
		styleRoot = styleContext.submit(transitionView, frame);
		check(styleRoot.style.background.red == 1.0,
			'released style transition must snap to target instead of freezing mid-way: red=${styleRoot.style.background.red}');
		transitionView.selected = false;
		styleContext.submit(transitionView, frame);
		check(styleContext.animations.activeCount > 0, "style transitions must animate again after release");
		frame.deltaSeconds = 0.45;
		styleRoot = styleContext.submit(transitionView, frame);
		check(styleRoot.style.background.red == 0.0, "subsequent style transition must complete after release");
		styleContext.dispose();

		// 2. ScrollbarVisibilityController must resume and settle instead of freezing mid-fade across release.
		var scrollContext = new UiContext();
		scrollContext.buildContext.environment.scrollbarVisibility = ScrollbarVisibility.Auto;
		var scrollStyle = new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(80)};
		var contentStyle = new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(600)};
		var scrollController = new ScrollController();
		var scrollView = new ScrollView("live-scroll",
			new Column("content", [], contentStyle),
			scrollStyle,
			ScrollAxis.Vertical,
			scrollController);
		frame.deltaSeconds = 0.0;
		scrollContext.pointerMove(-20, -20);
		scrollContext.submit(scrollView, frame);
		scrollContext.pointerMove(20, 20);
		scrollContext.submit(scrollView, frame);
		frame.deltaSeconds = 0.15;
		var scrollRoot = scrollContext.submit(scrollView, frame);
		check(scrollbarThumbAlpha(scrollRoot) > 0.0, "hovered scrollbar must be fading in before release");
		scrollContext.pointerMove(220, 100);
		frame.deltaSeconds = 0.05;
		scrollRoot = scrollContext.submit(scrollView, frame);
		var midAlpha = scrollbarThumbAlpha(scrollRoot);
		check(midAlpha > 0.0 && scrollContext.animations.activeCount > 0,
			"scrollbar must be mid-fade-out before release");

		scrollContext.releaseRetained();
		check(scrollContext.animations.activeCount == 0, "release must cancel scrollbar animation handle");
		frame.deltaSeconds = 0.0;
		scrollRoot = scrollContext.submit(scrollView, frame);
		check(scrollContext.animations.activeCount > 0,
			"rebuild after release must re-track an unfinished scrollbar fade");
		frame.deltaSeconds = 0.5;
		scrollRoot = scrollContext.submit(scrollView, frame);
		check(scrollbarThumbAlpha(scrollRoot) == 0.0 && scrollContext.animations.activeCount == 0,
			'scrollbar must finish fading out after release instead of sticking: alpha=${scrollbarThumbAlpha(scrollRoot)}');
		scrollContext.dispose();

		// 3. AnimationController, SpringController, and determinate ProgressBar must recover cleanly after release.
		var progressContext = new UiContext();
		var standaloneTween = new AnimationController(progressContext.animations);
		standaloneTween.play(0.0, 1.0, 0.4);
		var standaloneSpring = new SpringController(0.0, 180.0, 24.0, 1.0, 0.001, progressContext.animations);
		standaloneSpring.setTarget(1.0);
		check(standaloneTween.active && standaloneTween.isScheduled(), "tween must be active before release");
		check(standaloneSpring.active && standaloneSpring.isScheduled(), "spring must be active before release");

		frame.deltaSeconds = 0.0;
		var progressNode = progressContext.submit(new ProgressBar("live-progress", 0.0, 0.0, 1.0,
			animationDuration: 0.4), frame);
		var painterState:haxeon.ui.core.State<ProgressPainter> = progressContext.stateStore.handle(progressNode.id);
		var painter = painterState.value;
		progressContext.submit(new ProgressBar("live-progress", 1.0, 0.0, 1.0, animationDuration: 0.4), frame);
		frame.deltaSeconds = 0.15;
		progressContext.submit(new ProgressBar("live-progress", 1.0, 0.0, 1.0, animationDuration: 0.4), frame);
		check(painter.tween.value > 0.0 && painter.tween.value < 1.0 && painter.tween.isScheduled(),
			'progress tween must be in flight before release: value=${painter.tween.value}');

		progressContext.releaseRetained();
		check(!standaloneTween.active && !standaloneTween.isScheduled(),
			"release must clear AnimationController active state");
		check(!standaloneSpring.active && !standaloneSpring.isScheduled(),
			"release must clear SpringController active state");
		check(!painter.tween.active && !painter.tween.isScheduled(),
			"release must clear ProgressBar tween active state");

		frame.deltaSeconds = 0.0;
		progressContext.submit(new ProgressBar("live-progress", 1.0, 0.0, 1.0, animationDuration: 0.4), frame);
		check(painter.tween.active && painter.tween.isScheduled() && progressContext.animations.activeCount > 0,
			"rebuild after release must re-track an unfinished determinate ProgressBar tween");
		frame.deltaSeconds = 0.5;
		progressContext.submit(new ProgressBar("live-progress", 1.0, 0.0, 1.0, animationDuration: 0.4), frame);
		check(painter.tween.value == 1.0 && !painter.tween.active,
			'determinate ProgressBar must finish reaching its target after release: value=${painter.tween.value}');
		progressContext.dispose();
	}

	static function scrollbarThumbAlpha(root:RenderNode):Float {
		var color = root.children[1].children[0].children[0].style.background;
		return color == null ? -1.0 : color.alpha;
	}
}

private class TransitionBoxView implements View {
	public var selected:Bool;

	public function new(selected:Bool)
		this.selected = selected;

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(40)};
		return context.styled(context.rootId("box"), LayoutVisualKind.Box,
			new StyleIdentity(Button.WidgetType, "live-box", "live-box"), style,
			selected ? StyleState.Selected : StyleState.empty());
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

@:test function liveUiRetainedAnimationsRecover():Void
	LiveUiHooksTests.checkRetainedAnimationsRecover();
#end
