import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.widgets.controls.AngleDial;
import std.test.Expect;

@:test function dialDeltaIsTheShortestTurn():Void {
	Expect.near(AngleDial.deltaAngle(350.0, 10.0), 20.0);
	Expect.near(AngleDial.deltaAngle(10.0, 350.0), -20.0);
	Expect.near(AngleDial.deltaAngle(0.0, 725.0), 5.0);
	Expect.near(AngleDial.deltaAngle(-170.0, 170.0), -20.0);
}

@:test function dialRefusesValuesItCannotShow():Void {
	Expect.throws(() -> new AngleDial("", Float.NaN));
	Expect.throws(() -> new AngleDial("", 0.0, options: {minimum: 10.0, maximum: 10.0}));
	Expect.throws(() -> new AngleDial("", 0.0, options: {snap: -1.0}));
	Expect.throws(() -> new AngleDial("", 0.0, options: {detents: [0.0, Float.NaN]}));
}

#if !wasm
/** A dial whose caller takes every change. */
private class DialCase {
	public final log:Array<String> = [];
	public final harness:ControlHarness;
	public var value:Float;

	public function new(value:Float, ?options:AngleDialOptions, enabled:Bool = true) {
		this.value = value;
		harness = new ControlHarness(AngleDial.Kind, () -> new AngleDial("Heading", this.value, next -> {
			this.value = next;
			log.push("change");
		}, options, enabled:));
	}

	public function expect(value:Float, ?told:Float):Void {
		Expect.near(this.value, value, 1e-3);
		Expect.near(harness.value(), told ?? value, 1e-3);
	}

	/** Sends the pointer to the direction `angle` from the centre, `radius` pixels out. */
	public function point(send:(Float, Float, Null<UiModifier>) -> Void, angle:Float, ?modifiers:UiModifier,
			radius:Float = 30.0):Void {
		var geometry = harness.geometry();
		var radians = angle * Float.PI / 180.0;
		send(geometry.x + geometry.width * 0.5 + radius * radians.sin(),
			geometry.y + geometry.height * 0.5 - radius * radians.cos(), modifiers);
	}

	public function down(angle:Float, ?modifiers:UiModifier, radius:Float = 30.0):Void
		point((x, y, held) -> harness.down(x, y, held), angle, modifiers, radius);

	public function move(angle:Float, ?modifiers:UiModifier, radius:Float = 30.0):Void
		point((x, y, held) -> harness.move(x, y, held), angle, modifiers, radius);

	public function up(angle:Float, ?modifiers:UiModifier):Void
		point((x, y, held) -> harness.up(x, y, held), angle, modifiers);
}

@:test function dialKeysTurnIt():Void {
	var dial = new DialCase(0.0, {minimum: -90.0, maximum: 90.0});
	var expected:Array<{key:UiKey, modifiers:UiModifier, value:Float}> = [
		{key: UiKey.Right, modifiers: UiModifier.empty(), value: 1.0},
		{key: UiKey.Up, modifiers: UiModifier.Shift, value: 1.1},
		{key: UiKey.Left, modifiers: UiModifier.Shift, value: 1.0},
		{key: UiKey.Down, modifiers: UiModifier.empty(), value: 0.0},
		{key: UiKey.PageUp, modifiers: UiModifier.empty(), value: 15.0},
		{key: UiKey.PageDown, modifiers: UiModifier.empty(), value: 0.0},
		{key: UiKey.End, modifiers: UiModifier.empty(), value: 90.0},
		{key: UiKey.PageUp, modifiers: UiModifier.empty(), value: 90.0},
		{key: UiKey.Home, modifiers: UiModifier.empty(), value: -90.0}
	];
	for (press in expected) {
		dial.harness.press(press.key, press.modifiers);
		dial.expect(press.value);
	}
	// Without limits there is no end to go to.
	var free = new DialCase(30.0);
	free.harness.press(UiKey.End);
	free.expect(30.0);
}

@:test function dialKeysStepBetweenDetents():Void {
	var dial = new DialCase(50.0, {detents: [0.0, 45.0, 90.0]});
	for (value in [90.0, 90.0]) {
		dial.harness.press(UiKey.Right);
		dial.expect(value);
	}
	for (value in [45.0, 0.0, 0.0]) {
		dial.harness.press(UiKey.Left);
		dial.expect(value);
	}
}

@:test function dialFollowsThePointerAcrossTheTop():Void {
	var dial = new DialCase(300.0);
	dial.down(340.0);
	dial.expect(340.0);
	dial.move(355.0);
	dial.move(10.0);
	// The caller gets the whole turn; the angle told to assistive technology is within one.
	dial.expect(370.0, 10.0);
	dial.move(350.0);
	dial.up(350.0);
	dial.expect(350.0);
	dial.move(90.0);
	dial.expect(350.0);
}

@:test function dialDoesNotSwingAroundAtItsCentre():Void {
	var dial = new DialCase(0.0);
	dial.down(10.0);
	dial.move(10.0, radius: 1.0);
	dial.move(190.0, radius: 1.0);
	dial.move(190.0);
	dial.expect(10.0);
	// From there it turns with the pointer again.
	dial.move(200.0);
	dial.expect(20.0);
}

@:test function dialShiftSnapsADrag():Void {
	var dial = new DialCase(0.0);
	dial.down(82.0);
	dial.move(97.0, UiModifier.Shift);
	dial.expect(90.0);
	dial.move(99.0, UiModifier.Shift);
	dial.expect(105.0);
	// Letting go of Shift goes back to the pointer.
	dial.move(100.0);
	dial.expect(100.0);
	var coarse = new DialCase(0.0, {snap: 45.0, maximum: 100.0});
	coarse.down(130.0, UiModifier.Shift);
	coarse.expect(90.0);
}

@:test function dialShiftIsFineWithoutASnap():Void {
	var dial = new DialCase(20.0, {snap: 0.0});
	dial.down(90.0, UiModifier.Shift);
	dial.expect(20.0);
	dial.move(100.0, UiModifier.Shift);
	dial.expect(21.0);
	dial.move(110.0);
	dial.expect(31.0);
}

@:test function dialStaysWithinItsLimits():Void {
	var dial = new DialCase(0.0, {minimum: -45.0, maximum: 45.0});
	dial.down(90.0);
	dial.expect(45.0);
	dial.move(80.0);
	dial.expect(35.0);
	dial.up(80.0);
	dial.harness.ui.accessibilityAction(dial.harness.node().id.value, AccessibilityRequestAction.Decrement, null, -1,
		-1,
		2);
	dial.harness.frame();
	dial.expect(33.0);
}

@:test function dialShowsWhatTheCallerAccepted():Void {
	var accepted = 0.0;
	var asked:Array<Float> = [];
	var harness = new ControlHarness(AngleDial.Kind, () -> new AngleDial("Heading", accepted, next -> {
		asked.push(next);
		if (next <= 2.0) accepted = next;
	}, {accepted: () -> accepted}));
	harness.press(UiKey.Right, repeats: 3);
	Expect.near(harness.value(), 2.0);
	Expect.equal([for (angle in asked) '${angle.round()}'].join(","), "1,2,3,3");
}

@:test function dialAnnouncesItsGestures():Void {
	var log:Array<String> = [];
	var refuses = false;
	var dial = new DialCase(10.0, {gestures: {onBegin: event -> {
		log.push("begin");
		if (refuses) event.preventDefault();
	},
		onFinish: kept -> log.push(kept ? "keep" : "drop"),
		onHold: event -> {
		log.push("hold");
		if (refuses) event.preventDefault();
	},
		onRelease: () -> log.push("release")}});
	dial.down(20.0);
	dial.up(30.0);
	dial.expect(30.0);
	dial.harness.press(UiKey.Right, repeats: 1);
	dial.expect(32.0);
	Expect.equal(log.join(","), "begin,keep,hold,release");
	// A cancelled drag shows the value from before it again.
	dial.down(90.0);
	dial.expect(90.0);
	dial.harness.cancel();
	Expect.near(dial.harness.value(), 32.0, 1e-3);
	dial.value = 32.0;
	log.truncate(0);
	refuses = true;
	dial.down(200.0);
	dial.move(210.0);
	dial.harness.press(UiKey.Right, repeats: 1);
	dial.expect(33.0);
	Expect.equal(log.join(","), "begin,hold,release");
}

@:test function dialDisabledDoesNotTurn():Void {
	var dial = new DialCase(10.0, enabled: false);
	dial.down(90.0);
	dial.harness.press(UiKey.Right);
	dial.expect(10.0);
	Expect.equal(dial.log.length, 0);
}
#end
