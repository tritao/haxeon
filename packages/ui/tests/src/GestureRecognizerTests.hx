import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.gestures.GestureRecognizer;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.GestureDetector;
import std.test.Expect;

/** A component around a detector, so an equal detector keeps the body that mounted it. */
private struct Host implements Component implements Equatable {
	public static final Kind = StyleType("gesture-host");
	public static var bodies = 0;

	final content:Child;

	public function new(content:View) this.content = Child(content);

	public function kind():StyleType
		return Kind;

	public function body(context:BuildContext):ViewRoot {
		bodies++;
		return context.build(content.view);
	}
}

/** A plain box for the detector to cover. */
private struct Pad implements View implements Equatable {
	final width:Float;
	final height:Float;

	public function new(width:Float, height:Float) {
		this.width = width;
		this.height = height;
	}

	public function build(context:BuildContext):ViewRoot
		return context.createNode(context.rootId("pad"), LayoutVisualKind.Box,
			LayoutStyle {width = LayoutAxis.fixed(width), height = LayoutAxis.fixed(height)});
}

/** A plain view around `content`, built whole each frame. */
private struct Plain implements View implements Equatable {
	final content:Child;

	public function new(content:View) this.content = Child(content);

	public function build(context:BuildContext):ViewRoot
		return context.build(content.view);
}

function pad():View
	return Pad(200.0, 100.0);

/** Recognizers compare by what they recognize and which callbacks they have, not by the functions. */
@:test function recognizersAreValues():Void {
	var tap = GestureRecognizer.tap(_ -> {});
	Expect.that(tap == GestureRecognizer.tap(_ -> {}), "taps with other functions are equal");
	Expect.that(tap != GestureRecognizer.tap(_ -> {}, 4.0), "taps with other tolerances differ");
	Expect.that(tap != GestureRecognizer.tap(), "a tap without a callback differs from one with");
	Expect.that(tap != GestureRecognizer.longPress(_ -> {}), "a tap differs from a long press");
	var threw = try {
		GestureRecognizer.doubleTap(_ -> {}, 0.0);
		false;
	} catch (_:Exception) true;
	Expect.that(threw, "a double tap without a time window throws");
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
/**
 * Submits a host around a detector three times, each with a new tap callback, wrapped by `wrap`: the host keeps its body,
 * and a tap calls the newest callback.
 */
function tapCallsTheNewest(wrap:(View) -> View):Void {
	var ui = UiContext(LayoutSession.create());
	ui.buildContext.checkComponentRoots = true;
	var frame = LayoutFrame(300, 200);
	var calls:Array<String> = [];
	Host.bodies = 0;
	for (name in ["first", "second", "third"])
		ui.submit(wrap(Host(GestureDetector(pad(), [GestureRecognizer.tap(_ -> calls.push(name))]))), frame);
	Expect.that(Host.bodies == 1, 'an equal detector keeps the host\'s body, not ${Host.bodies} bodies');
	ui.pointerDown(20.0, 20.0, 0);
	ui.pointerUp(20.0, 20.0, 0);
	Expect.that(calls.join(",") == "third", 'the kept detector calls the newest callback, not ${calls}');
	ui.dispose();
}

/** A root described again with new callbacks is kept, and calls them. */
@:test function keptRootCallsTheNewestCallback():Void
	tapCallsTheNewest(view -> view);

/** A component under a plain root, built whole each frame, is kept and calls the newest callback. */
@:test function keptDetectorCallsTheNewestCallback():Void
	tapCallsTheNewest(view -> Plain(view));

/**
 * A fast horizontal release is a swipe in its direction, timed by the events, and a slow one is not; two pointers on
 * the detector are a pinch.
 */
@:test function swipeAndPinch():Void {
	var ui = UiContext(LayoutSession.create());
	var frame = LayoutFrame(300, 200);
	var swipes:Array<Int> = [];
	var pinch:Array<String> = [];
	var lastScale = 0.0;
	ui.submit(GestureDetector(pad(), [GestureRecognizer.swipe(event -> swipes.push(event.direction)),
		GestureRecognizer.pinch(_ -> pinch.push("begin"), event -> {
			pinch.push("update");
			lastScale = event.scale;
		}, _ -> pinch.push("end"))],
			LayoutStyle {width = LayoutAxis.fixed(200.0), height = LayoutAxis.fixed(100.0)}), frame);
	ui.pointerDown(150.0, 50.0, 0, timestamp: 1.0);
	ui.pointerMove(100.0, 50.0, timestamp: 1.01);
	ui.pointerUp(30.0, 52.0, 0, timestamp: 1.02);
	Expect.that(swipes.length == 1 && swipes[0] == GestureRecognizer.SwipeLeft,
		'a fast leftward release swipes left, not ${swipes}');
	ui.pointerDown(150.0, 50.0, 0, timestamp: 2.0);
	ui.pointerMove(120.0, 50.0, timestamp: 2.1);
	ui.pointerUp(90.0, 50.0, 0, timestamp: 2.2);
	Expect.that(swipes.length == 1, '300 px/s is too slow to swipe, not ${swipes}');

	ui.pointerDown(80.0, 50.0, 0, pointerId: 1);
	ui.pointerDown(120.0, 50.0, 0, pointerId: 2);
	ui.pointerMove(160.0, 50.0, pointerId: 2);
	ui.pointerUp(160.0, 50.0, 0, pointerId: 2);
	ui.pointerUp(80.0, 50.0, 0, pointerId: 1);
	Expect.that(pinch.join(",") == "begin,update,end", 'two pointers begin, update and end a pinch, not ${pinch}');
	Expect.that(lastScale > 1.9 && lastScale < 2.1,
		'spreading the pointers to twice their distance scales by 2, not $lastScale');
	Expect.that(swipes.length == 1, "a pinch's pointers do not swipe");
	ui.dispose();
}
#end
