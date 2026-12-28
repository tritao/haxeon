import haxeon.ui.FontCollection;
import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.editing.EditorDocument;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyDescriptor.PropertyDescriptorOptions;
import haxeon.ui.properties.PropertyEditor;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.properties.PropertyValue.PropertyType;
import haxeon.ui.widgets.controls.Slider;
import haxeon.ui.widgets.controls.SliderGestures.SliderGestureHandlers;
import std.reactive.Signal;
import std.test.Expect;

#if !wasm
/** A slider whose caller takes every change, and what it was told, in order. */
private class SliderCase {
	public final log:Array<String> = [];
	public final harness:ControlHarness;
	public var value:Float;

	/** Handlers that write to `log`; `refuses` prevents the default of a drag's start and of a held key. */
	public function handlers(refuses:Bool = false):SliderGestureHandlers
		return {onBegin: event -> {
			log.push("begin");
			if (refuses) event.preventDefault();
		},
			onFinish: kept -> log.push(kept ? "keep" : "drop"),
			onHold: event -> {
			log.push("hold");
			if (refuses) event.preventDefault();
		},
			onRelease: () -> log.push("release")};

	public function new(value:Float, maximum:Float = 100.0, step:Float = 1.0, ?fineStep:Float,
			?gestures:(SliderCase) -> SliderGestureHandlers, enabled:Bool = true) {
		this.value = value;
		harness = new ControlHarness(Slider.Kind, () -> new Slider("Level", this.value, 0.0, maximum, step, next -> {
			this.value = next;
			log.push("change");
		}, enabled:, gestures: gestures == null ? null : gestures(this), fineStep:));
	}

	/** Expects both the caller and the control to have `value`. */
	public function expect(value:Float):Void {
		Expect.near(this.value, value);
		Expect.near(harness.value(), value);
	}

	/** The x of the pointer for `fraction` of the track. */
	public function at(fraction:Float):Float {
		var geometry = harness.geometry();
		return geometry.x + 10.0 + (geometry.width - 20.0) * fraction;
	}

	public function y():Float
		return harness.geometry().y + harness.geometry().height * 0.5;
}

@:test function sliderKeysStepFineAndCoarse():Void {
	var slider = new SliderCase(50.0);
	var expected:Array<{key:UiKey, modifiers:UiModifier, value:Float}> = [
		{key: UiKey.Right, modifiers: UiModifier.empty(), value: 51.0},
		{key: UiKey.Up, modifiers: UiModifier.Shift, value: 51.1},
		{key: UiKey.Left, modifiers: UiModifier.Shift, value: 51.0},
		{key: UiKey.PageUp, modifiers: UiModifier.empty(), value: 56.0},
		{key: UiKey.Down, modifiers: UiModifier.empty(), value: 55.0},
		{key: UiKey.PageDown, modifiers: UiModifier.empty(), value: 50.0},
		{key: UiKey.Home, modifiers: UiModifier.empty(), value: 0.0},
		{key: UiKey.PageDown, modifiers: UiModifier.empty(), value: 0.0},
		{key: UiKey.End, modifiers: UiModifier.empty(), value: 100.0},
		{key: UiKey.Tab, modifiers: UiModifier.empty(), value: 100.0}
	];
	for (press in expected) {
		slider.harness.press(press.key, press.modifiers);
		slider.expect(press.value);
	}
}

@:test function sliderPageKeysMoveAtLeastAStep():Void {
	var slider = new SliderCase(4.0, 10.0, 2.0);
	slider.harness.press(UiKey.PageUp);
	slider.expect(6.0);
}

@:test function sliderTakesItsFineStep():Void {
	var slider = new SliderCase(50.0, step: 10.0, fineStep: 2.0);
	slider.harness.press(UiKey.Right, UiModifier.Shift);
	slider.expect(52.0);
	Expect.near(new Slider("", 0.0, step: 0.5).fineStep, 0.05);
	Expect.throws(() -> new Slider("", 0.0, fineStep: 0.0));
	Expect.throws(() -> new Slider("", 0.0, fineStep: Math.NaN));
}

@:test function sliderDragIsOneGesture():Void {
	var slider = new SliderCase(50.0, gestures: test -> test.handlers());
	slider.harness.down(slider.at(0.2), slider.y());
	slider.harness.move(slider.at(0.3), slider.y());
	slider.harness.up(slider.at(0.3), slider.y());
	slider.harness.move(slider.at(0.9), slider.y());
	slider.expect(30.0);
	Expect.equal(slider.log.join(","), "begin,change,change,keep");
}

@:test function sliderDragEndsWithAnyButton():Void {
	var slider = new SliderCase(50.0, gestures: test -> test.handlers());
	slider.harness.down(slider.at(0.2), slider.y(), button: 1);
	slider.expect(50.0);
	slider.harness.down(slider.at(0.2), slider.y());
	// The release of another button takes the pointer from the slider, which then sees no later release.
	slider.harness.up(slider.at(0.2), slider.y(), button: 1);
	slider.harness.move(slider.at(0.9), slider.y());
	slider.harness.up(slider.at(0.9), slider.y());
	slider.expect(20.0);
	Expect.equal(slider.log.join(","), "begin,change,keep");
}

@:test function sliderDragCanBeRefused():Void {
	var slider = new SliderCase(50.0, gestures: test -> test.handlers(true));
	slider.harness.down(slider.at(0.2), slider.y());
	slider.harness.move(slider.at(0.3), slider.y());
	slider.harness.up(slider.at(0.3), slider.y());
	slider.expect(50.0);
	Expect.equal(slider.log.join(","), "begin");
}

@:test function sliderCancelGoesBackOnlyForACallerThatIsTold():Void {
	var told = new SliderCase(50.0, gestures: test -> {onFinish: kept -> {
		test.log.push(kept ? "keep" : "drop");
		if (!kept) test.value = 50.0;
	}
	});
	told.harness.down(told.at(0.2), told.y());
	told.harness.cancel();
	told.expect(50.0);
	Expect.equal(told.log.join(","), "change,drop");
	told.harness.describe();
	told.expect(50.0);
	var untold = new SliderCase(50.0);
	untold.harness.down(untold.at(0.2), untold.y());
	untold.harness.cancel();
	untold.expect(20.0);
}

@:test function sliderHeldKeyIsOneGesture():Void {
	var slider = new SliderCase(50.0, gestures: test -> test.handlers());
	slider.harness.press(UiKey.Right, repeats: 2);
	slider.expect(53.0);
	Expect.equal(slider.log.join(","), "change,hold,change,hold,change,release");
	slider.log.truncate(0);
	slider.harness.press(UiKey.Tab);
	Expect.equal(slider.log.join(","), "");
	// Losing the focus lets go of the key, once.
	slider.harness.keyDown(UiKey.Right);
	slider.harness.ui.clearFocus();
	slider.harness.frame();
	Expect.equal(slider.log.join(","), "change,release");
}

@:test function sliderRepeatCanBeRefused():Void {
	var slider = new SliderCase(50.0, gestures: test -> test.handlers(true));
	slider.harness.press(UiKey.Right, repeats: 2);
	slider.expect(51.0);
	Expect.equal(slider.log.join(","), "change,hold,hold,release");
}

@:test function sliderDisabledHasNoGestures():Void {
	var slider = new SliderCase(50.0, gestures: test -> test.handlers(), enabled: false);
	slider.harness.press(UiKey.Right, repeats: 1);
	slider.harness.down(slider.at(0.2), slider.y());
	slider.harness.up(slider.at(0.2), slider.y());
	slider.expect(50.0);
	Expect.equal(slider.log.length, 0);
}

/** With Shift the slider of a whole-number property still moves, by whole numbers. */
@:test function sliderOfAWholeNumberStaysWhole():Void {
	var count = new Signal<Int>(5), step = 1.0;
	function describe():PropertyDescriptor return new PropertyDescriptor("count", "Count", PropertyType.Int,
		() -> PropertyValue.Int(count.value), (_, value) -> switch value {
			case Int(next): count.value = next;
			default: Expect.fail('The slider wrote $value');
		}, new PropertyDescriptorOptions {minimum = 0, maximum = 100, step = step});
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	ui.buildContext.setCommandContext(new CommandContext(new EditorDocument("slider")));
	var harness = new ControlHarness(Slider.Kind, () -> new PropertyEditor([describe()]), ui);
	harness.press(UiKey.Right, UiModifier.Shift);
	Expect.equal(count.value, 6);
	step = 20.0;
	harness.describe();
	harness.press(UiKey.Right, UiModifier.Shift);
	Expect.equal(count.value, 8);
}
#end
