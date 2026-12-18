import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.BoundText;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import std.reactive.Signal;
import std.test.Expect;

/** A component the outer scope describes with equal inputs every time, so its body is kept. */
class FeedbackBody implements Stateful<FeedbackBar> {
	public static final Kind = new StyleType("body");

	final value:Int;
	final revision:Signal<Int>;
	public function new(value:Int, revision:Signal<Int>) {
		this.value = value;
		this.revision = revision;
	}
	public function kind():StyleType
		return Kind;
	public function inputsEqual(previous:View):Bool {
		if (!(previous is FeedbackBody)) return false;
		var other:FeedbackBody = cast previous;
		return value == other.value && revision == other.revision;
	}
	public function createState(context:BuildContext):FeedbackBar
		return new FeedbackBar();
	public function body(context:BuildContext, bar:FeedbackBar):ViewRoot
		return new FeedbackGeometry(revision, bar).build(context);
}

/** Whether the feedback bar shows: its body's mount state. */
class FeedbackBar implements Observable {
	public var value:Bool = false;
	public function new() {}
}

class FeedbackGeometry implements View {
	final revision:Signal<Int>;
	final shown:FeedbackBar;
	public function new(revision:Signal<Int>, shown:FeedbackBar) {
		this.revision = revision;
		this.shown = shown;
	}
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle {width = LayoutAxis.fixed(100), height = LayoutAxis.fixed(100)};
		var root = context.createNode(context.rootId("viewport"), LayoutVisualKind.Box, style);
		root.states = context.interactionStates.get(root.id);
		var barStyle = new LayoutStyle();
		// The bar shows once the first frame is built: its body reruns alone for it, and the outer scope after it.
		barStyle.width = LayoutAxis.fixed(5);
		barStyle.height = LayoutAxis.fixed(shown.value ? 40 : 0);
		barStyle.positioning = LayoutPositioning.Absolute;
		barStyle.positionX = shown.value ? 50 : 0;
		barStyle.visible = shown.value;
		root.add(context.createNode(context.rootId("bar"), LayoutVisualKind.Box, barStyle));
		context.afterBuild(() -> {
			if (!shown.value) shown.value = true;
			if (revision.value == 0) revision.value = 1;
		});
		return root;
	}
}

class NativeScopeFeedbackMain {
	public static function scopeGeometryFeedback():Void {
		var session = LayoutSession.create(), ui = new UiContext(session), revision = new Signal<Int>(0);
		var view:View = new TrackedScope("feedback", () -> {
			var _ = revision.value;
			return new FeedbackBody(1, revision);
		});
		ui.verifyRetentionEvery = 1;
		var frame = new LayoutFrame(200, 200);
		var builds = 0;
		function build():View {
			builds++;
			return view;
		}
		ui.submit(new KeyedRoot("feedback", build), frame);
		var before = builds;
		var mounted = ui.root;
		if (mounted == null) return Expect.fail("check 3");
		ui.interactionStates.set(mounted.id, StyleState.Pressed);
		revision.value = 2;
		ui.submit(new KeyedRoot("feedback", build), frame);
		// The local update needs no outer build; every-frame verification still performs its fresh build.
		if (builds != before + 1) return Expect.fail("check 2");
		mounted = ui.root;
		if (mounted == null) return Expect.fail("check 4");
		ui.interactionStates.set(mounted.id, StyleState.empty());
		before = builds;
		ui.submit(new KeyedRoot("feedback", build), frame);
		if (builds != before + 1) return Expect.fail("check 5");
		var valid = ui.verifyRetention(frame) == null;
		ui.dispose();
		session.dispose();
		if (!valid) return Expect.fail("the retained tree differs from a full build");
	}

	public static function liveText():Bool {
		var fonts = FontCollection.create();
		fonts.add(TestFiles.TEXT_FONT);
		var session = LayoutSession.create(), ui = new UiContext(session, fonts);
		ui.verifyRetentionEvery = 1;
		var source = new Signal<String>("one"), frame = new LayoutFrame(200, 100);
		var view:View = new BoundText("live", () -> source.value);
		// A component root, so frames that only update the binding keep the mounted node.
		var root:View = new KeyedRoot("live", () -> view);
		ui.submit(root, frame);
		var mounted = ui.root;
		if (mounted == null) return false;
		var revision = mounted.contentRevision;
		source.value = "a much longer value";
		ui.submit(root, frame);
		mounted = ui.root;
		if (mounted == null) {
			println("LIVE TEXT missing changed root");
			return false;
		}
		if (mounted.text != source.value || mounted.contentRevision != revision + 1) {
			println("LIVE TEXT changed: text="
				+ mounted.text + " revision=" + revision + "->" + mounted.contentRevision);
			return false;
		}
		revision = mounted.contentRevision;
		source.value = "temporary";
		source.value = "a much longer value";
		ui.submit(root, frame);
		mounted = ui.root;
		if (mounted == null || mounted.contentRevision != revision) {
			println("LIVE TEXT unchanged revision");
			return false;
		}
		// A binding's announced text must never hide an unrelated style mutation. On the root of a component it is caught as a
		// caller's change to that root.
		var width = mounted.style.width;
		var mountedStyle = mounted.style;
		mountedStyle.width = LayoutAxis.fixed(111);
		mounted.style = mountedStyle;
		source.value = "another value";
		var rejected = false;
		try ui.submit(root, frame) catch (error:Exception) {
			var message = '$error';
			rejected = message.indexOf("changed outside a build") >= 0 || message.indexOf("A caller changed") >= 0;
		}
		var mountedStyle = mounted.style;
		mountedStyle.width = width;
		mounted.style = mountedStyle;
		// The rejected frame is built again before the next case.
		ui.submit(root, frame);
		mounted = ui.root;
		if (mounted == null) return false;
		mounted.text = "unannounced text";
		ui.buildContext.requestBindingFrame();
		var textRejected = false;
		try ui.submit(root, frame) catch (error:Exception) {
			textRejected = '$error'.indexOf("changed outside a build") >= 0;
		}
		ui.dispose();
		session.dispose();
		fonts.dispose();
		if (!rejected) println("LIVE TEXT unrelated style edit was not rejected");
		if (!textRejected) println("LIVE TEXT unannounced text edit was not rejected");
		return rejected && textRejected;
	}

	/**
	 * A node that leaves in pass 0 of a feedback frame and returns with the same ID in pass 1 does not adopt its
	 * committed predecessor (pass 0 already unmounted it from the diff index). Its parent must still recognise the
	 * un-adopted child as a child change so the stand-in is admitted and the committed subtree leaves, keeping NativeKit's
	 * finalCount exact.
	 */
	public static function feedbackTransientUnmountRemount():Void {
		var session = LayoutSession.create(), ui = new UiContext(session);
		ui.verifyRetentionEvery = 1;
		var showCard = new Signal<Bool>(true);
		var restoreInFeedback = false;
		var frame = new LayoutFrame(200, 200);
		var view:View = new KeyedRoot("transient-remount", () -> new TransientRemountView(showCard, () -> {
			if (restoreInFeedback && !showCard.value) {
				restoreInFeedback = false;
				showCard.value = true;
			}
		}));
		ui.submit(view, frame);
		// Frame 2: pass 0 drops `card` (and its 2 children), afterBuild restores `showCard` so pass 1 rebuilds `card`
		// with the same IDs under `container` before `session.publish` runs.
		restoreInFeedback = true;
		showCard.value = false;
		ui.submit(view, frame);
		// Frame 3: another edit to `container` verifies the committed generation was transferred cleanly to the stand-ins.
		showCard.value = false;
		ui.submit(view, frame);
		showCard.value = true;
		ui.submit(view, frame);
		var valid = ui.verifyRetention(frame) == null;
		ui.dispose();
		session.dispose();
		if (!valid) Expect.fail("retained tree differed after feedback transient unmount/remount");
	}

	/**
	 * A freshly built child whose inputs live in its constructor (so `marks == 0`) replacing a committed child under a
	 * parent with unchanged child IDs must still be visited on publish so its style updates reach NativeKit and its
	 * committed generation transfers cleanly.
	 */
	public static function zeroMarksReplacementLeaf():Void {
		var session = LayoutSession.create(), ui = new UiContext(session);
		ui.verifyRetentionEvery = 1;
		var extraCount = new Signal<Int>(0);
		var frame = new LayoutFrame(200, 200);
		var view:View = new KeyedRoot("zero-marks-leaf", () -> new ZeroMarksLeafView(extraCount));
		ui.submit(view, frame);
		// Frame 2: add a zero-marks sibling so `container` has `ChildrenChanged` (without `ChangedBelow` or
		// `PlacedBelow`) while `leaf` is rebuilt with `marks == 0`. `clearMarks` must still clear `leaf.replaced`.
		extraCount.value = 1;
		ui.submit(view, frame);
		// Frame 3: rebuild `container` + `leaf` again; `leaf` must adopt Frame 2's committed `leaf`, not Frame 1's
		// unsubmitted predecessor.
		extraCount.value = 2;
		ui.submit(view, frame);
		var valid = ui.verifyRetention(frame) == null;
		ui.dispose();
		session.dispose();
		if (!valid) Expect.fail("retained tree differed after zero-marks leaf replacement");
	}

	/**
	 * A settled replacement (`marks == 0`, `replaced != null`) placed under a newly-admitted parent must still be
	 * descended into by `admit` so its committed generation is updated before `clearMarks` clears `replaced`.
	 */
	public static function admittedParentWithSettledReplacement():Void {
		var session = LayoutSession.create();
		session.verifyTransactions = true;
		var frame = new LayoutFrame(200, 200);
		var root = RenderNode.box(51000,
			new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(200)});
		var oldParent = RenderNode.box(51001, new LayoutStyle {
			width = LayoutAxis.fixed(100),
			height = LayoutAxis.fixed(50)
		});
		var child = RenderNode.box(51002,
			new LayoutStyle {width = LayoutAxis.fixed(40), height = LayoutAxis.fixed(20)});
		oldParent.add(child);
		root.add(oldParent);
		session.submit(root, frame, true);

		// Pass 0: move `child` under a brand-new (admitted) parent and solve so `child`'s layout box adopts `newParent`.
		oldParent.remove(child);
		var newParent = RenderNode.box(51003, new LayoutStyle {
			width = LayoutAxis.fixed(100),
			height = LayoutAxis.fixed(50)
		});
		newParent.add(child);
		newParent.add(RenderNode.box(51004, new LayoutStyle {
			width = LayoutAxis.fixed(10),
			height = LayoutAxis.fixed(10)
		}));
		root.add(newParent);
		session.solve(root, frame, true);

		// Pass 1 (before publish): replace `child` in place with an identical-style replacement and solve again so
		// `childReplacement.marks` settles to 0 while `childReplacement.replaced == child` and `newParent` is still admitted.
		var childReplacement = RenderNode.box(51002, new LayoutStyle {
			width = LayoutAxis.fixed(40),
			height = LayoutAxis.fixed(20)
		});
		newParent.replaceChild(child, childReplacement);
		session.submit(root, frame, true);

		// Next frame: mutating `newParent` must not re-admit `childReplacement` as an unknown node.
		newParent.add(RenderNode.box(51005, new LayoutStyle {
			width = LayoutAxis.fixed(10),
			height = LayoutAxis.fixed(10)
		}));
		session.submit(root, frame, true);
		session.dispose();
	}
}

private class TransientRemountView implements View {
	final showCard:Signal<Bool>;
	final onAfterBuild:Void->Void;
	public function new(showCard:Signal<Bool>, onAfterBuild:Void->Void) {
		this.showCard = showCard;
		this.onAfterBuild = onAfterBuild;
	}
	public function build(context:BuildContext):ViewRoot {
		var rootStyle = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(200)};
		var root = context.createNode(context.rootId("root"), LayoutVisualKind.Box, rootStyle);
		var containerStyle = new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fit()};
		var container = context.createNode(context.id("container"), LayoutVisualKind.Box, containerStyle);
		if (showCard.value) {
			var cardStyle = new LayoutStyle {width = LayoutAxis.fixed(160), height = LayoutAxis.fit()};
			var card = context.createNode(context.id("card"), LayoutVisualKind.Box, cardStyle);
			var leafStyle = new LayoutStyle {width = LayoutAxis.fixed(40), height = LayoutAxis.fixed(20)};
			card.add(context.createNode(context.id("leaf-a"), LayoutVisualKind.Box, leafStyle));
			card.add(context.createNode(context.id("leaf-b"), LayoutVisualKind.Box, leafStyle));
			container.add(card);
		}
		root.add(container);
		context.afterBuild(onAfterBuild);
		return root;
	}
}

private class ZeroMarksLeafView implements View {
	final extraCount:Signal<Int>;
	public function new(extraCount:Signal<Int>) {
		this.extraCount = extraCount;
	}
	public function build(context:BuildContext):ViewRoot {
		var rootStyle = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(200)};
		var root = context.createNode(context.rootId("root"), LayoutVisualKind.Box, rootStyle);
		var containerStyle = new LayoutStyle {width = LayoutAxis.fixed(180), height = LayoutAxis.fixed(180)};
		var container = context.createNode(context.id("container"), LayoutVisualKind.Box, containerStyle);
		var leafStyle = new LayoutStyle {width = LayoutAxis.fixed(20), height = LayoutAxis.fixed(20)};
		container.add(context.createNode(context.id("leaf"), LayoutVisualKind.Box, leafStyle));
		for (index in 0...extraCount.value) {
			var extraStyle = new LayoutStyle {width = LayoutAxis.fixed(10), height = LayoutAxis.fixed(10)};
			container.add(context.createNode(context.id("extra-" + index), LayoutVisualKind.Box, extraStyle));
		}
		root.add(container);
		return root;
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function scopeGeometryFeedback():Void
	NativeScopeFeedbackMain.scopeGeometryFeedback();

@:test function feedbackTransientUnmountRemount():Void
	NativeScopeFeedbackMain.feedbackTransientUnmountRemount();

@:test function zeroMarksReplacementLeaf():Void
	NativeScopeFeedbackMain.zeroMarksReplacementLeaf();

@:test function admittedParentWithSettledReplacement():Void
	NativeScopeFeedbackMain.admittedParentWithSettledReplacement();
#end

// Shapes text with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
@:test function liveTextFeedback():Void
	Expect.that(NativeScopeFeedbackMain.liveText(),
		"live text edits were not reported, or unrelated edits were not rejected");
#end
