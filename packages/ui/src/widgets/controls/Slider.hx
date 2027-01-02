package haxeon.ui.widgets.controls;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.controls.SliderGestures.SliderGestureHandlers;
import haxeon.ui.widgets.controls.SliderGestures.SliderKeys;

/**
 * Horizontal value slider with Haxe-owned pointer, keyboard, and semantic behavior. It draws only its track and thumb:
 * show a visible label, usually with the value, beside it.
 *
 * The caller owns the value: an edit updates the slider's adopted state, which reruns the slider's scope at once,
 * and reports it through `onChange`; a parent that builds again with another value replaces it.
 */
struct Slider implements Stateful<SliderState> implements Equatable {
	/** The style type of Slider's nodes, "slider". */
	public static final Kind = StyleType("slider");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;

	/** The theme's rules for sliders, over its tokens. */
	@:processWide("the theme's rules, only ever read")
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(Kind), [
			StyleValue.colorToken(StyleProperty.SliderTrackColor, \ThemeTokens.borderStrong),
			StyleValue.colorToken(StyleProperty.SliderFillColor, \ThemeTokens.accent),
			StyleValue.colorToken(StyleProperty.SliderThumbColor, \ThemeTokens.textPrimary)
		]),
		ThemeRules.rule(ThemeRules.select(Kind, null, StyleState.Disabled), [
			StyleValue.colorToken(StyleProperty.SliderTrackColor, \ThemeTokens.border),
			StyleValue.colorToken(StyleProperty.SliderFillColor, \ThemeTokens.border),
			StyleValue.colorToken(StyleProperty.SliderThumbColor, \ThemeTokens.textDisabled)
		])
	];

	/** The name assistive technology announces; not drawn. */
	public final accessibleName:String;
	/** The current value, between `minimum` and `maximum`. */
	public final value:Float;

	/** The value at the start of the track. */
	public final minimum:Float;

	/** The value at the end of the track: greater than `minimum`. */
	public final maximum:Float;

	/**
	 * The increment the arrow keys move by and a drag snaps to. Page Up and Page Down move by a twentieth of the range, and at
	 * least by this.
	 */
	public final step:Float;

	/** The increment the arrow keys move by with Shift held: a tenth of `step` unless given. */
	public final fineStep:Float;

	/** Whether the slider reacts to input. */
	public final enabled:Bool;

	/** Called with each new value as the user moves the thumb. */
	public final onChange:Null<Handler<(Float) -> Void>>;

	final gestures:SliderGestures;

	/** The caller's style: the fields it assigns, over the theme's slider size (`ThemeTokens.sliderWidth`, `choiceHeight`). */
	public final style:Null<LayoutStyle>;

	/**
	 * A slider from `minimum` to `maximum` showing `value`, clamped into that range. `gestures` tells the caller where a drag
	 * or key press starts and ends. Give `fineStep` when the value has a smallest step, as a whole number has. Throws when a
	 * number is not finite, the range is empty, or a step is not positive.
	 */
	public function new(accessibleName:String,
			value:Float,
			minimum:Float = 0.0,
			maximum:Float = 1.0,
			step:Float = 0.01,
			?onChange:(Float) -> Void,
			?style:LayoutStyle,
			enabled:Bool = true, ?styleId:String,
			?gestures:SliderGestureHandlers,
			?fineStep:Float) {
		this.styleId = styleId;
		var fine = fineStep ?? step / 10.0;
		if (!finite(minimum) || !finite(maximum) || !finite(value) || !finite(step) || !finite(fine)
			|| maximum <= minimum || step <= 0.0 || fine <= 0.0) {
			throw Exception('Slider values and range are invalid: value $value, range $minimum to $maximum, step $step, fine step $fine');
		}
		this.accessibleName = accessibleName ?? "";
		this.minimum = minimum;
		this.maximum = maximum;
		this.step = step;
		this.fineStep = fine;
		this.value = value.clamp(minimum, maximum);
		this.onChange = onChange == null ? null : Handler(onChange);
		this.gestures = SliderGestures(gestures);
		this.style = style;
		this.enabled = enabled;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):SliderState
		return SliderState(value);

	public function updateState(state:SliderState):Void
		state.adopt(value);

	public function body(context:BuildContext, state:SliderState):ViewRoot {
		var nodeId = context.rootId("slider");
		var style = defaultStyle(context);
		style.assignFrom(this.style);
		// The user's last setting, until the caller gives a different value; the handlers below change it between builds.
		var value = state.value;
		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = StyleIdentity(Kind, styleId);
		var computed = context.resolveStyled(nodeId, identity, style, authored, null);
		var node = context.createResolvedNodeFromBox(nodeId, LayoutVisualKind.Custom, computed.toNodeStyleBox());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		node.semantics = Semantics(AccessibilityRole.Slider, accessibleName, '$value',
			states: enabled ? haxeon.ui.semantics.Semantics.AccessibilityState.empty()
			: haxeon.ui.semantics.Semantics.AccessibilityState.Disabled,
			actions: AccessibilityAction.SetValue | AccessibilityAction.Increment | AccessibilityAction.Decrement,
			numericValue: value, numericMinimum: minimum, numericMaximum: maximum);

		// Moves to the multiple of `increment`, counted from the minimum, that is nearest to `next`.
		var snapTo = (next:Float, increment:Float) -> {
			if (!enabled || !finite(next)) return;
			var bounded = next.clamp(minimum, maximum);
			var snapped = minimum + ((bounded - minimum) / increment + 0.5).toInt() * increment;
			bounded = snapped.clamp(minimum, maximum);
			if (bounded == value) return;
			value = bounded;
			state.value = bounded;
			var handler = onChange;
			handler?.call(value);
		};
		var setValue = (next:Float) -> snapTo(next, step);
		var valueAtPointer = (event:UiEvent) -> {
			var geometry = node.resolved;
			if (geometry == null) return;
			var point = geometry.viewportToLayout(event.x, event.y);
			var usableWidth = (geometry.width - 20.0).max(1.0);
			var fraction = ((point.x - geometry.x - 10.0) / usableWidth).clamp(0.0, 1.0);
			setValue(minimum + fraction * (maximum - minimum));
		};
		node.onPaint((canvas, geometry) -> {
			var liveStyle = node.computedStyle ?? computed;
			var accent = liveStyle.getColor(StyleProperty.SliderFillColor);
			var muted = liveStyle.getColor(StyleProperty.SliderTrackColor);
			var foreground = liveStyle.getColor(StyleProperty.SliderThumbColor);
			var y = geometry.height * 0.5;
			var start = 10.0;
			var end = (start + 1.0).max(geometry.width - 10.0);
			var knob = start + (end - start) * ((value - minimum) / (maximum - minimum));
			canvas.fillRect(Rect(start, y - 2.0, end - start, 4.0), muted);
			canvas.fillRect(Rect(start, y - 2.0, (knob - start).max(1.0), 4.0), accent);
			canvas.fillRect(Rect(knob - 6.0, y - 8.0, 12.0, 16.0), foreground);
		});
		node.on(UiEventKind.PointerDown, event -> {
			if (!enabled || event.button != 0) return;
			if (!gestures.begin(event)) return;
			event.capturePointer();
			state.dragging = true;
			state.dragStart = value;
			valueAtPointer(event);
			event.preventDefault();
		});
		node.on(UiEventKind.PointerMove, event -> {
			if (state.dragging) valueAtPointer(event);
		});
		// The release of any button ends the pointer's capture, and with it the drag.
		node.on(UiEventKind.PointerUp, _ -> {
			if (!state.dragging) return;
			state.dragging = false;
			gestures.commit();
		});
		node.on(UiEventKind.PointerCancel, _ -> {
			if (!state.dragging) return;
			state.dragging = false;
			if (!gestures.cancel()) return;
			// The caller may give the value it had before the drag, which is then no new one for the state to adopt.
			value = state.dragStart;
			state.value = value;
		});
		gestures.onKeys(node, state.keys, event -> enabled && edits(event.key), event -> {
			var arrow = event.modifiers.contains(UiModifier.Shift) ? fineStep : step;
			var page = step.max((maximum - minimum) / 20.0);
			switch event.key {
				case UiKey.Left, UiKey.Down: snapTo(value - arrow, arrow);
				case UiKey.Right, UiKey.Up: snapTo(value + arrow, arrow);
				case UiKey.PageDown: setValue(value - page);
				case UiKey.PageUp: setValue(value + page);
				case UiKey.Home: setValue(minimum);
				case UiKey.End: setValue(maximum);
				default:
			}
		});
		node.on(UiEventKind.AccessibilitySetValue, event -> {
			if (event.text != null) {
				var parsed = parseNumericValue(event.text);
				if (parsed != null) setValue(parsed);
			}
		});
		node.on(UiEventKind.AccessibilityIncrement, event -> setValue(value + step * event.accessibilitySteps()));
		node.on(UiEventKind.AccessibilityDecrement, event -> setValue(value - step * event.accessibilitySteps()));
		return node;
	}

	/** Whether `key` moves the thumb. */
	static function edits(key:UiKey):Bool
		return switch key {
			case UiKey.Left, UiKey.Right, UiKey.Up, UiKey.Down, UiKey.PageUp, UiKey.PageDown, UiKey.Home,
				UiKey.End: true;
			default: false;
		};

	static function defaultStyle(context:BuildContext):LayoutStyle {
		var tokens = context.theme.tokens;
		var result = LayoutStyle {
			width = LayoutAxis.fixed(tokens.sliderWidth),
			height = LayoutAxis.fixed(context.pixels(tokens.choiceHeight))
		};
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;

	static function parseNumericValue(value:String):Null<Float>
		return switch Float.parse(value.trim()) {
			case Ok(number) if (finite(number)): number;
			case _: null;
		}
}

/** A slider's state while it is mounted: the value the user set, and whether a pointer is dragging the thumb. */
class SliderState implements Observable {

	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:Float;

	@:unobservable internal var dragging = false;

	/** The value before the drag, which a cancelled one goes back to. */
	@:unobservable internal var dragStart:Float;

	/** The keys held down, which outlive a build. */
	@:unobservable internal final keys = SliderKeys();

	internal function new(internal var value:Float) {
		given = value;
		dragStart = value;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:Float):Void {
		if (value == given) return;
		given = value;
		this.value = value;
	}
}
