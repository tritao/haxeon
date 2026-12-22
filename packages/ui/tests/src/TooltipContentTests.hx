import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.host.UiHostRuntime.UiHostFrameState;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.SizedBox;
import haxeon.ui.widgets.overlays.Tooltip;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

/** A box whose root writes its resolved width into a signal its build read, so the next frame runs its scope again. */
class WidthBox implements View {
	final width:Signal<Float>;

	public function new(width:Signal<Float>) this.width = width;

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.stretch(), height = LayoutAxis.fixed(20)};
		var root = context.createNode(context.rootId("box"), LayoutVisualKind.Box, style);
		root.add(new Text("width " + width.value).build(context));
		root.onResolved(geometry -> {
			if (width.value != geometry.width) width.value = geometry.width;
		});
		return root;
	}
}

/** Records frame deltas for testing continuous animations that implement DelayedAnimation with zero delay. */
class ZeroDelayAnimation implements DelayedAnimation {
	public var totalDelta:Float = 0.0;
	public var lastDelta:Float = -1.0;

	public function new() {}

	public function delaySeconds():Float
		return 0.0;

	public function advance(deltaSeconds:Float):Bool {
		lastDelta = deltaSeconds;
		totalDelta += deltaSeconds;
		return true;
	}
}

/** A tooltip builds its content only while it is shown, and is still placed inside the viewport when it appears. */
class TooltipContentTests {
	static function check(ok:Bool, message:String):Void {
		if (!ok) throw message;
	}

	static function hints(root:RenderNode):Int {
		var count = 0;
		root.walk(node -> {
			if (node.text == "Hint") count++;
		});
		return count;
	}

	static function visible(node:RenderNode):Bool {
		var geometry:ResolvedLayoutItem = cast node.resolved;
		return geometry.visible;
	}

	/** Submits frames of `seconds` each until `done` holds or `limit` frames pass; returns the last tree. */
	static function settle(ui:UiContext, view:View, frame:LayoutFrame, seconds:Float, limit:Int,
			done:RenderNode->Bool):RenderNode {
		var root:Null<RenderNode> = null;
		for (_ in 0...limit) {
			frame.deltaSeconds = seconds;
			root = ui.submit(view, frame);
			if (done(root)) break;
		}
		if (root == null) throw new Exception("Settling submitted no frame");
		return root;
	}

	/** Positioned tooltips in the tree, and how many of them TooltipOverlayHost has lifted to the root. */
	static function tooltips(root:RenderNode):{count:Int, lifted:Int} {
		var count = 0, lifted = 0;
		root.walk(node -> {
			if (node.styleType != "tooltip") return;
			count++;
			if (node.parent == root) lifted++;
		});
		return {count: count, lifted: lifted};
	}

	/**
	 * A TrackedScope that runs again alone (no root build) builds its positioned tooltip in its anchor again. The overlay
	 * host must lift it in the place of the one it lifted before, or the next submit has two nodes with one ID.
	 * `mode`: "signal" reruns for a signal written between frames, "feedback" for one written in onResolved,
	 * "content" makes the scope the host's content itself, so its rerun replaces the overlay's root.
	 */
	static function checkScopedTooltip(ui:UiContext, frame:LayoutFrame, mode:String):Void {
		var bump = new Signal<Int>(0), width = new Signal<Float>(-1.0);
		var bodyRuns = 0, viewBuilds = 0;
		function content():View {
			bump.value;
			bodyRuns++;
			var tip = new Tooltip(new Button("Anchor", null, () -> {}),
				new Text("Hint"), placement: TooltipPlacement.Above, fillAnchor: true);
			return mode == "feedback" ? new Column([
				new Keyed("box", new WidthBox(width)),
				new Keyed("tip", tip)
			]) : new Column([new Keyed("tip", tip)]);
		}
		var scope = new TrackedScope("scoped-" + mode, content);
		var view = function():View {
			viewBuilds++;
			return new TooltipOverlayHost(mode == "content" ? scope : new Column([
				new Keyed("outside", new Text("Outside")),
				new Keyed("scope", scope)
			]));
		};
		var key = "scoped-tooltip-" + mode;
		// The box's first width is written once the first frame resolves, which runs the scope again alone.
		var root = ui.submit(new KeyedRoot(key, view), frame);
		if (mode != "feedback") for (_ in 0...2) root = ui.submit(new KeyedRoot(key, view), frame);
		var builds = viewBuilds, runs = mode == "feedback" ? 1 : bodyRuns;
		if (mode != "feedback") bump.value = 1;
		for (_ in 0...3) root = ui.submit(new KeyedRoot(key, view), frame);
		check(bodyRuns > runs, mode + ": the scope did not run again");
		check(viewBuilds == builds, mode + ": the scope did not run alone (the root view was built again)");
		var found = tooltips(root);
		check(found.count == 1 && found.lifted == 1, mode + ": expected one lifted tooltip, found " + found.count + " ("
			+ found.lifted + " lifted)");
		// A root build after the scope ran alone puts the tooltip back in its current anchor before lifting it again.
		bump.value = 2;
		var forced = ui.submit(view(), frame);
		found = tooltips(forced);
		check(found.count == 1 && found.lifted == 1, mode + ": a root build after the rerun left " + found.count
			+ " tooltips (" + found.lifted + " lifted)");
	}

	public static function checkTooltipContent():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var frame = new LayoutFrame(256.0, 192.0);

		// Inline tooltip: the node exists while hidden, with no content.
		var inlineTip = new Tooltip(new Button("Anchor"), new Text("Hint"));
		var root = ui.submit(inlineTip, frame);
		check(root.children.length == 2, "an inline tooltip is an anchor and a tooltip node");
		check(!visible(root.children[1]), "the inline tooltip starts hidden");
		check(root.children[1].children.length == 0, "a hidden inline tooltip built its content");
		check(hints(root) == 0, "hidden inline content is in the tree");
		var anchor:ResolvedLayoutItem = cast root.children[0].resolved;
		ui.pointerMove(anchor.x + 4.0, anchor.y + 4.0);
		root = ui.submit(inlineTip, frame);
		check(visible(root.children[1]), "hovering the anchor did not show the inline tooltip");
		check(hints(root) == 1, "the shown inline tooltip has no content");
		ui.pointerMove(250.0, 190.0);
		root = ui.submit(inlineTip, frame);
		check(!visible(root.children[1]), "leaving the anchor did not hide the inline tooltip");
		check(hints(root) == 0, "the hidden inline tooltip kept its content");

		// An inline tooltip overlapping the previous row must not trap hover or clicks.
		var clicks = 0;
		var target = new Tooltip(new Button("Previous", null, () -> clicks++), new Text("Previous hint"));
		var source = new Tooltip(new Button("Next"), new Text("Hint"));
		var pair = new haxeon.ui.widgets.layout.Column([
			new haxeon.ui.widgets.Keyed("target", target),
			new haxeon.ui.widgets.Keyed("source", source)
		]);
		root = ui.submit(pair, frame);
		var sourceBounds = root.children[1].children[0].globalBounds();
		ui.pointerMove(sourceBounds.x + 4, sourceBounds.y + sourceBounds.height / 2);
		root = ui.submit(pair, frame);
		var overlay = root.children[1].children[1];
		check(visible(overlay), "the overlapping tooltip did not appear");
		var targetBounds = root.children[0].globalBounds();
		var overlayBounds = overlay.globalBounds();
		var px = targetBounds.x.max(overlayBounds.x) + 4;
		var py = targetBounds.y.max(overlayBounds.y) + 4;
		check(px < (targetBounds.x + targetBounds.width).min(overlayBounds.x + overlayBounds.width)
			&& py < (targetBounds.y + targetBounds.height).min(overlayBounds.y + overlayBounds.height),
			"the regression fixture must overlap the neighbouring button");
		var path = ui.events.hitTestPath(px, py);
		check(path.indexOf(root.children[0]) >= 0 && path.indexOf(overlay) < 0,
			"the tooltip intercepted its neighbour's hit target");
		ui.pointerMove(px, py);
		ui.pointerDown(px, py, 0);
		ui.pointerUp(px, py, 0);
		check(clicks == 1, "the neighbouring button cannot be clicked through the tooltip");
		root = ui.submit(pair, frame);
		check(!visible(root.children[1].children[1]), "the old tooltip stayed visible after moving to its neighbour");
		check(visible(root.children[0].children[1]), "the neighbouring tooltip did not replace the old tooltip");
		ui.clearFocus();
		ui.pointerLeave();

		// Side-placed tooltip: shown after its hover delay, placed inside the viewport.
		for (placement in [TooltipPlacement.Below, TooltipPlacement.Above, TooltipPlacement.Right]) {
			var side = new Tooltip(new Button("Anchor"), new Text("Hint"),
				placement:, delaySeconds: 0.5);
			root = ui.submit(side, frame);
			check(hints(root) == 0, "a hidden " + placement + " tooltip built its content");
			anchor = cast root.children[0].resolved;
			ui.pointerMove(anchor.x + 4.0, anchor.y + 4.0);
			check(!ui.animations.needsFrame && ui.animations.waitSeconds() > 0,
				"waiting for a tooltip requested continuous rebuilding frames");
			root = settle(ui, side, frame, 0.2, 2, tree -> hints(tree) > 0);
			check(hints(root) == 0, "a " + placement + " tooltip appeared before its hover delay");
			root = settle(ui, side, frame, 0.2, 6, tree -> hints(tree) > 0);
			check(hints(root) == 1, "a " + placement + " tooltip never showed its content");
			var tip = root.children[1];
			check(visible(tip), "a " + placement + " tooltip has content but is hidden");
			var bounds = tip.globalBounds();
			check(bounds.width > 0.0 && bounds.height > 0.0, "a " + placement + " tooltip has no size");
			if (placement == TooltipPlacement.Above) {
				// The anchor is at the top of the frame, so a tooltip above it is above the viewport; it must still sit above the anchor.
				check(bounds.y + bounds.height <= root.children[0].globalBounds().y + 0.5,
					"an Above tooltip is not above its anchor");
			} else {
				check(bounds.x >= -0.5 && bounds.y >= -0.5 && bounds.x + bounds.width <= 256.5
					&& bounds.y + bounds.height <= 192.5,
					"a " + placement + " tooltip is outside the viewport");
			}
			// Clicking the anchor directly must dismiss its visible tooltip immediately (even when the anchor itself is the hit target).
			ui.pointerDown(anchor.x + 1, anchor.y + 1, 0);
			ui.pointerUp(anchor.x + 1, anchor.y + 1, 0);
			root = ui.submit(side, frame);
			check(hints(root) == 0, "clicking the anchor left its " + placement + " tooltip visible");
			ui.clearFocus();
			ui.pointerMove(250.0, 190.0);
			root = settle(ui, side, frame, 0.2, 6, tree -> hints(tree) == 0);
			check(hints(root) == 0, "a " + placement + " tooltip kept its content after the pointer left");
			ui.key(UiEventKind.KeyDown, UiKey.Tab);
			check(ui.focus.focusedId != null && ui.focus.focusedId.equals(root.children[0].id),
				"the tooltip anchor cannot receive keyboard focus");
			root = ui.submit(side, frame);
			check(hints(root) == 1, "keyboard focus did not show the tooltip");
			ui.clearFocus();
			root = ui.submit(side, frame);
			check(hints(root) == 0, "the tooltip stayed visible after keyboard focus left");
		}
		// A tooltip that gives cut text whole shows over a cut label, and over a whole one does not start its delay.
		var whole = Tooltip(Button("Anchor"), Text("Hint"),
			placement: TooltipPlacement.Right, onlyWhenTruncated: true);
		root = ui.submit(whole, frame);
		anchor = cast root.children[0].resolved;
		ui.pointerMove(anchor.x + 4, anchor.y + 4);
		root = settle(ui, whole, frame, 0.2, 8, _ -> false);
		check(hints(root) == 0 && ui.animations.activeCount == 0,
			"a tooltip over text shown whole started a timer or showed content");
		ui.pointerLeave();
		var cut = Tooltip(SizedBox(MiddleEllipsisText("A label far too long for its box"), LayoutAxis.fixed(60)),
			Text("Hint"), placement: TooltipPlacement.Right, onlyWhenTruncated: true);
		root = ui.submit(cut, frame);
		anchor = cast root.children[0].resolved;
		ui.pointerMove(anchor.x + 4, anchor.y + 4);
		root = settle(ui, cut, frame, 0.2, 8, tree -> hints(tree) > 0);
		check(hints(root) == 1, "a tooltip over cut text did not show");
		for (mode in ["signal", "feedback", "content"]) checkScopedTooltip(ui, frame, mode);
		fonts.dispose();
	}

	/**
	 * Host-frame scheduling for delayed tooltip timers: idle wall time before hover is not subtracted from a fresh
	 * delay, re-triggering an active delay after idle preserves its handle and resets freshness without a manual
	 * remove, and TooltipHoverGroup sleeps between deadlines instead of requesting continuous frames.
	 */
	@:access(haxeon.ui.animation.AnimationScheduler)
	public static function checkTooltipDelayScheduling():Void {
		var scheduler = new AnimationScheduler();
		var frameRequests = 0;
		scheduler.onFrameRequested = () -> frameRequests++;
		var frameState = new UiHostFrameState(256, 192);
		frameState.nextDelta(10.0);

		function runHostFrame(timeSeconds:Float):Float {
			var wait = scheduler.beginHostFrame();
			defer scheduler.endHostFrame();
			var delta = frameState.nextDelta(timeSeconds, wait >= 0.0 ? wait + 0.1 : 0.1);
			scheduler.advance(delta);
			return delta;
		}

		// 1. Idle-then-tooltip-delay: 5 seconds of idle wall time must not eat into a freshly started 0.5 s delay.
		var shown = false;
		var delay = new TooltipHoverDelay(scheduler, value -> shown = value, 0.5);
		defer delay.dispose();
		delay.start();
		check(frameRequests == 1, "starting a tooltip delay outside a wait-aware frame should request one frame");
		check(!scheduler.needsFrame && scheduler.waitSeconds() == 0.5, "fresh tooltip delay should sleep for 0.5 s");
		runHostFrame(15.0);
		check(!shown, "idle wall time before hover must not trigger the tooltip immediately");
		check((delay.delaySeconds() - 0.5).abs() < 0.001,
			"fresh delay should still have its full 0.5 s after the idle frame");
		check(!scheduler.needsFrame && (scheduler.waitSeconds() - 0.5).abs() < 0.001,
			"settled tooltip delay should report its remaining wait");
		runHostFrame(15.5);
		check(shown && scheduler.activeCount == 0, "tooltip delay did not fire after its 0.5 s wait elapsed");

		// 2. Re-triggered delay after idle: re-tracking preserves handle identity and protects against prior idle time.
		shown = false;
		delay.start();
		var handle = scheduler.track(delay);
		runHostFrame(20.0);
		check(handle.active && !shown && (delay.delaySeconds() - 0.5).abs() < 0.001,
			"settling frame should leave the restarted delay intact");
		var requestsBeforeRetrigger = frameRequests;
		delay.start();
		check(handle.active && scheduler.track(delay) == handle,
			"re-tracking an active delay must preserve its existing AnimationHandle");
		check(frameRequests > requestsBeforeRetrigger, "re-tracking outside a wait scope should request a frame");
		runHostFrame(20.4);
		check(!shown && (delay.delaySeconds() - 0.5).abs() < 0.001,
			"idle time before a re-triggered delay must not be subtracted on the next host frame");
		runHostFrame(20.9);
		check(shown && !handle.active && scheduler.activeCount == 0,
			"re-triggered tooltip delay did not fire after its full wait");

		// 3. TooltipHoverGroup sleeping & wait-aware host frame suppression.
		var current:Null<String> = null;
		var group = new TooltipHoverGroup(scheduler, key -> current = key, 0.5);
		defer group.dispose();
		var requestsBeforeScope = frameRequests;
		scheduler.beginHostWaitScope();
		group.enter("first");
		var skipped = scheduler.endHostWaitScope();
		check(skipped && frameRequests == requestsBeforeScope,
			"a delayed group wait started during a wait-aware host frame should defer its frame request");
		check(current == null && !scheduler.needsFrame && (scheduler.waitSeconds() - 0.5).abs() < 0.001,
			"TooltipHoverGroup should sleep until its hover delay expires");
		runHostFrame(30.0);
		check(current == null && (scheduler.waitSeconds() - 0.5).abs() < 0.001,
			"idle wall time must not advance a fresh TooltipHoverGroup wait");
		// Moving to another item before the delay expires resets the wait without losing sleep behavior.
		group.enter("second");
		runHostFrame(30.3);
		check(current == null && (scheduler.waitSeconds() - 0.5).abs() < 0.001,
			"re-entering another group item must reset freshness and keep sleeping");
		runHostFrame(30.8);
		check(current == "second" && scheduler.activeCount == 0,
			"TooltipHoverGroup did not show the hovered item after its delay");
		// Moving while visible switches immediately with no active timer.
		group.enter("third");
		check(current == "third" && scheduler.activeCount == 0 && group.waitSeconds() == 0.0,
			"switching between items while visible should be immediate");
		// Leaving starts the 0.4 s hide grace sleeping rather than drawing every frame.
		group.leave("third");
		check(current == "third" && !scheduler.needsFrame && (scheduler.waitSeconds() - 0.4).abs() < 0.001,
			"TooltipHoverGroup hide grace should sleep for 0.4 s");
		runHostFrame(31.0);
		runHostFrame(31.4);
		check(current == null && scheduler.activeCount == 0,
			"TooltipHoverGroup did not hide after its 0.4 s leave grace");

		// 4. Re-tracking an active continuous animation (plain Animation or DelayedAnimation with delaySeconds() == 0)
		//    between host frames must NOT reset freshness and must still advance by the full frame delta.
		var continuous = new ZeroDelayAnimation();
		var loop = new LoopAnimation(1.0);
		var continuousHandle = scheduler.track(continuous);
		var loopHandle = scheduler.track(loop);
		defer continuousHandle.cancel();
		defer loopHandle.cancel();
		runHostFrame(40.0);
		check(continuous.totalDelta == 0.0 && loop.phase == 0.0,
			"first host frame should settle newly tracked continuous animations without subtracting prior idle time");
		check(scheduler.track(continuous) == continuousHandle && scheduler.track(loop) == loopHandle,
			"re-tracking active continuous animations must preserve their existing handles");
		check(!scheduler.hasFreshDelayed(), "continuous animations must not register as fresh delayed animations");
		runHostFrame(40.05);
		check((continuous.lastDelta - 0.05).abs() < 0.001 && (continuous.totalDelta - 0.05).abs() < 0.001,
			"re-tracked zero-delay animation must advance by full frame delta");
		check((loop.phase - 0.05).abs() < 0.001,
			"re-tracked plain continuous animation must advance by full frame delta");
		// Steady repeated re-tracks on subsequent frames continue advancing smoothly.
		scheduler.track(continuous);
		scheduler.track(loop);
		runHostFrame(40.10);
		check((continuous.lastDelta - 0.05).abs() < 0.001 && (continuous.totalDelta - 0.10).abs() < 0.001,
			"repeatedly re-tracked zero-delay animation must keep advancing smoothly");
		check((loop.phase - 0.10).abs() < 0.001,
			"repeatedly re-tracked plain continuous animation must keep advancing smoothly");
	}
}

@:test function tooltipDelayScheduling():Void
	TooltipContentTests.checkTooltipDelayScheduling();

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function tooltipContent():Void
	TooltipContentTests.checkTooltipContent();
#end
