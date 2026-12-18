package haxeon.ui.widgets.controls;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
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

/**
 * Horizontal value slider with Haxe-owned pointer, keyboard, and semantic behavior. It draws only its track and thumb:
 * show a visible label, usually with the value, beside it.
 *
 * The caller owns the value: an edit updates the slider's adopted state, which reruns the slider's scope at once,
 * and reports it through `onChange`; a parent that builds again with another value replaces it.
 */
class Slider implements Stateful<SliderState> {
	/** The style type of Slider's nodes, "slider". */
	public static final WidgetType = new StyleType("slider");

	/** The theme's rules for sliders, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(WidgetType), [
			StyleValue.colorToken(StyleProperty.SliderTrackColor, \ThemeTokens.borderStrong),
			StyleValue.colorToken(StyleProperty.SliderFillColor, \ThemeTokens.accent),
			StyleValue.colorToken(StyleProperty.SliderThumbColor, \ThemeTokens.textPrimary)
		]),
		ThemeRules.rule(ThemeRules.select(WidgetType, null, StyleState.Disabled), [
			StyleValue.colorToken(StyleProperty.SliderTrackColor, \ThemeTokens.border),
			StyleValue.colorToken(StyleProperty.SliderFillColor, \ThemeTokens.border),
			StyleValue.colorToken(StyleProperty.SliderThumbColor, \ThemeTokens.textDisabled)
		])
	];

	/** Identifies the slider among its siblings, so its state survives rebuilds: required, and never empty. */
	public final key:String;

	/** The name assistive technology announces; not drawn. */
	public final accessibleName:String;
	/** The current value, between `minimum` and `maximum`. */
	public final value:Float;

	/** The value at the start of the track. */
	public final minimum:Float;

	/** The value at the end of the track: greater than `minimum`. */
	public final maximum:Float;

	/** The increment the arrow keys move by and a drag snaps to. */
	public final step:Float;

	/** Whether the slider reacts to input. */
	public final enabled:Bool;

	/** Called with each new value as the user moves the thumb. */
	public final onChange:Null<Float->Void>;

	/** The caller's style: the fields it assigns, over the theme's slider size (`ThemeTokens.sliderWidth`, `choiceHeight`). */
	public final style:Null<LayoutStyle>;

	/**
	 * A slider from `minimum` to `maximum` showing `value`, clamped into that range. Throws when a number is not finite,
	 * the range is empty, or `step` is not positive.
	 */
	public function new(key:String,
			accessibleName:String,
			value:Float,
			minimum:Float = 0.0,
			maximum:Float = 1.0,
			step:Float = 0.01,
			?onChange:Float->Void,
			?style:LayoutStyle,
			enabled:Bool = true) {
		if (key == null || key.isEmpty()
			|| !finite(minimum) || !finite(maximum) || !finite(value) || !finite(step) || maximum <= minimum || step
			<= 0.0)
			throw new Exception('Slider "$key" values and range are invalid: value $value, range $minimum to $maximum, step $step');
		this.key = key;
		this.accessibleName = accessibleName == null ? "" : accessibleName;
		this.minimum = minimum;
		this.maximum = maximum;
		this.step = step;
		this.value = value.clamp(minimum, maximum);
		this.onChange = onChange;
		this.style = style;
		this.enabled = enabled;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is Slider)) return false;
		var other:Slider = cast previous;
		return key == other.key && accessibleName == other.accessibleName && value == other.value
			&& minimum == other.minimum && maximum == other.maximum && step == other.step && enabled == other.enabled
			&& (onChange == null) == (other.onChange == null) && style == other.style;
	}


	public function createState(context:BuildContext):SliderState
		return new SliderState(value);

	public function updateState(state:SliderState):Void
		state.adopt(value);

	public function body(context:BuildContext, state:SliderState):ViewRoot {
		var nodeId = context.rootId("slider");
		var style = defaultStyle(context.theme.tokens).overriddenBy(this.style);
		// The user's last setting, until the caller gives a different value; the handlers below change it between builds.
		var value = state.value;
		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var identity = new StyleIdentity(WidgetType, key, key);
		var computed = context.resolveStyled(nodeId, identity, style, authored, null);
		var node = context.createResolvedNode(nodeId, LayoutVisualKind.Custom, computed.toNodeStyle());
		context.applyStyled(node, identity, computed, authored);
		node.focusable = enabled;
		node.enabled = enabled;
		var semantics = new Semantics(AccessibilityRole.Slider, accessibleName, '$value') {
			actions = AccessibilityAction.SetValue | AccessibilityAction.Increment
				| AccessibilityAction.Decrement,
			numericValue = value,
			numericMinimum = minimum,
			numericMaximum = maximum
		};
		if (!enabled) semantics.states |= haxeon.ui.semantics.Semantics.AccessibilityState.Disabled;
		node.semantics = semantics;

		var latest = context.latestOf(this);
		var setValue = (next:Float) -> {
			if (!enabled || !finite(next)) return false;
			var bounded = next.clamp(minimum, maximum);
			var snapped = minimum + ((bounded - minimum) / step + 0.5).toInt() * step;
			bounded = snapped.clamp(minimum, maximum);
			if (bounded == value) return false;
			value = bounded;
			state.value = bounded;
			var handler = latest().onChange;
			if (handler != null) handler(value);
			return true;
		};
		var valueAtPointer = (event:UiEvent) -> {
			if (node.resolved == null) return false;
			var geometry:ResolvedLayoutItem = cast node.resolved;
			var point = geometry.viewportToLayout(event.x, event.y);
			var usableWidth = (geometry.width - 20.0).max(1.0);
			var fraction = ((point.x - geometry.x - 10.0) / usableWidth).clamp(0.0, 1.0);
			return setValue(minimum + fraction * (maximum - minimum));
		};
		node.onPaint((canvas, geometry) -> {
			var liveStyle:haxeon.ui.style.ComputedStyle = cast node.computedStyle;
			var accent = liveStyle.getColor(StyleProperty.SliderFillColor);
			var muted = liveStyle.getColor(StyleProperty.SliderTrackColor);
			var foreground = liveStyle.getColor(StyleProperty.SliderThumbColor);
			var y = geometry.height * 0.5;
			var start = 10.0;
			var end = (start + 1.0).max(geometry.width - 10.0);
			var knob = start + (end - start) * ((value - minimum) / (maximum - minimum));
			canvas.fillRect(new Rect(start, y - 2.0, end - start, 4.0), muted);
			canvas.fillRect(new Rect(start, y - 2.0, (knob - start).max(1.0), 4.0), accent);
			canvas.fillRect(new Rect(knob - 6.0, y - 8.0, 12.0, 16.0), foreground);
		});
		node.on(UiEventKind.PointerDown, event -> {
			if (enabled && event.button == 0) {
				event.capturePointer();
				state.dragging = true;
				valueAtPointer(event);
				event.preventDefault();
			}
		});
		node.on(UiEventKind.PointerMove, event -> {
			if (state.dragging) valueAtPointer(event);
		});
		node.on(UiEventKind.PointerUp, _ -> {
			state.dragging = false;
		});
		node.on(UiEventKind.PointerCancel, _ -> {
			state.dragging = false;
		});

		var handleKey = (event:UiEvent) -> {
			if (!enabled) return;
			var handled = true;
			if (event.key == UiKey.Left || event.key == UiKey.Down) setValue(value - step);
			else if (event.key == UiKey.Right || event.key == UiKey.Up) setValue(value + step);
			else if (event.key == UiKey.Home) setValue(minimum);
			else if (event.key == UiKey.End) setValue(maximum);
			else handled = false;
			if (handled) event.preventDefault();
		};
		node.on(UiEventKind.KeyDown, handleKey);
		node.on(UiEventKind.KeyRepeat, handleKey);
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

	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.fixed(tokens.sliderWidth),
			height = LayoutAxis.fixed(tokens.choiceHeight)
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
	internal var value:Float;

	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:Float;

	@:unobservable internal var dragging = false;

	internal function new(value:Float) {
		this.value = value;
		given = value;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:Float):Void {
		if (value == given) return;
		given = value;
		this.value = value;
	}
}
