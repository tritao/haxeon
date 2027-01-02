package haxeon.ui.widgets.controls;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Path;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.ThemeTokens;
import haxeon.ui.widgets.controls.SliderGestures.SliderGestureHandlers;
import haxeon.ui.widgets.controls.SliderGestures.SliderKeys;

/** What an `AngleDial` may be given beyond its value. Angles are in degrees. */
typedef AngleDialOptions = {
	/** The smallest angle; without one the dial turns down freely. */
	?minimum:Float,

	/** The largest angle; without one the dial turns up freely. */
	?maximum:Float,

	/** Ascending angles that the keys step between, in place of whole degrees; each is marked on the ring. */
	?detents:Array<Float>,

	/** An angle marked on the ring, such as the one a reset goes back to. */
	?initial:Float,

	/**
	 * With Shift held, a drag rests at the multiples of this many degrees: 15 unless given. At 0, Shift makes a drag ten times
	 * finer instead.
	 */
	?snap:Float,

	/**
	 * The value the caller has after a change, read right after `onChange`. Give it when the caller can refuse or adjust a
	 * change: the dial then shows what became of it, where it would otherwise show what was asked.
	 */
	?accepted:() -> Float,

	/** Where a drag or key press starts and ends. */
	?gestures:SliderGestureHandlers
}

/**
 * Rotary control of an angle in degrees, 0 at the top and growing clockwise. It draws only the dial: show a visible label,
 * usually with the value, beside it.
 *
 * The value counts whole turns, so dragging across the top goes on from 360 to 361; without limits the dial tells assistive
 * technology the angle within one turn. The arrow keys turn it by 1°, by 0.1° with Shift held, and Page Up and Page Down by
 * 15°; Home and End go to the limits.
 *
 * The caller owns the value, as a `Slider`'s does.
 */
struct AngleDial implements Stateful<AngleDialState> implements Equatable {
	/** The kind of every angle dial, "angle-dial". */
	public static final Kind = StyleType("angle-dial");

	static inline final PageDegrees = 15.0;

	/** The pixels around the centre where the pointer has no reliable direction. */
	static inline final DeadRadius = 4.0;

	/** The name assistive technology announces; not drawn. */
	public final accessibleName:String;

	/** The angle in degrees, whole turns included. */
	public final value:Float;

	/** The smallest angle, or null. */
	public final minimum:Null<Float>;

	/** The largest angle, or null. */
	public final maximum:Null<Float>;

	/** Whether the dial reacts to input. */
	public final enabled:Bool;

	/** Called with each new angle as the user turns the dial. */
	public final onChange:Null<Handler<(Float) -> Void>>;

	/** The caller's style: the fields it assigns, over a dial of 72 by 72 pixels. */
	public final style:Null<LayoutStyle>;

	final detents:Array<Float>;
	final initial:Null<Float>;
	final snap:Float;
	final accepted:Null<Handler<() -> Float>>;
	final gestures:SliderGestures;

	/** A dial showing `value`. Throws when an angle is not finite, the limits leave no range, or `snap` is negative. */
	public function new(accessibleName:String, value:Float, ?onChange:(Float) -> Void, ?options:AngleDialOptions,
			?style:LayoutStyle, enabled:Bool = true) {
		minimum = options?.minimum;
		maximum = options?.maximum;
		detents = options?.detents ?? [];
		initial = options?.initial;
		snap = options?.snap ?? 15.0;
		var angles = detents.concat([value, minimum ?? 0.0, maximum ?? 0.0, initial ?? 0.0, snap]);
		if (!angles.all(angle -> angle.isFinite()) || snap < 0.0
			|| (minimum != null && maximum != null && maximum <= minimum)) {
			throw Exception('Angle dial values are invalid: value $value, range $minimum to $maximum, snap $snap');
		}
		this.accessibleName = accessibleName;
		this.value = value;
		this.onChange = onChange == null ? null : Handler(onChange);
		var read = options?.accepted;
		accepted = read == null ? null : Handler(read);
		gestures = SliderGestures(options?.gestures);
		this.style = style;
		this.enabled = enabled;
	}

	/** The shortest turn from the direction `from` to the direction `to`, from -180 to 180 degrees. */
	public static function deltaAngle(from:Float, to:Float):Float {
		var delta = (to - from) % 360.0;
		return if (delta > 180.0) delta - 360.0 else if (delta < -180.0) delta + 360.0 else delta;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):AngleDialState
		return AngleDialState(value);

	public function updateState(state:AngleDialState):Void
		state.adopt(value);

	public function body(context:BuildContext, state:AngleDialState):ViewRoot {
		var size = LayoutStyle {width = LayoutAxis.fixed(72.0), height = LayoutAxis.fixed(72.0)};
		var node = context.styledLocal(context.rootId("angle-dial"), LayoutVisualKind.Custom, StyleIdentity(Kind),
			size.overriddenBy(style), enabled ? StyleState.empty() : StyleState.Disabled);
		node.focusable = enabled;
		node.enabled = enabled;
		node.semantics = semantics(state.value);
		listenToPointer(node, state);
		gestures.onKeys(node, state.keys, event -> enabled && keyTarget(event, state.value) != null, event -> {
			// Read again: announcing a held key can end another edit, which may have moved the value.
			var next = keyTarget(event, state.value);
			if (next != null) turnTo(state, next);
		});
		node.on(UiEventKind.AccessibilityIncrement, event -> stepBy(state, event.accessibilitySteps(), 1));
		node.on(UiEventKind.AccessibilityDecrement, event -> stepBy(state, event.accessibilitySteps(), -1));
		node.on(UiEventKind.AccessibilitySetValue, event -> {
			switch Float.parse((event.text ?? "").trim()) {
				case Ok(angle) if (angle.isFinite()):
					turnTo(state, limited() ? angle : state.value + deltaAngle(state.value, angle));
				case _:
			}
		});
		var tokens = context.theme.tokens;
		node.onPaint((canvas, geometry) -> paint(canvas, geometry, tokens, state.value));
		return node;
	}

	function limited():Bool
		return minimum != null || maximum != null;

	function semantics(angle:Float):Semantics {
		var shown = limited() ? angle : withinTurn(angle);
		return Semantics(AccessibilityRole.Slider, accessibleName, '$shown degrees',
			states: enabled ? AccessibilityState.empty() : AccessibilityState.Disabled,
			actions: AccessibilityAction.SetValue | AccessibilityAction.Increment | AccessibilityAction.Decrement,
			numericValue: shown, numericMinimum: limited() ? minimum ?? angle - 360.0 : 0.0,
			numericMaximum: limited() ? maximum ?? angle + 360.0 : 360.0);
	}

	static function withinTurn(angle:Float):Float
		return (angle % 360.0 + 360.0) % 360.0;

	/** `angle` inside the limits, without the noise that adding up small turns leaves. */
	function bounded(angle:Float):Float {
		var result = angle;
		if (minimum != null) result = result.max(minimum);
		if (maximum != null) result = result.min(maximum);
		return result.roundTo(4);
	}

	/** Reports `angle`, and shows it or what the caller made of it. */
	function report(state:AngleDialState, angle:Float):Void {
		onChange?.call(angle);
		state.value = accepted == null ? angle : accepted.call();
	}

	function turnTo(state:AngleDialState, angle:Float):Void {
		var next = bounded(angle);
		if (enabled && next != state.value) report(state, next);
	}

	/** One step from `from`: `degrees`, or to the next detent that way, and none past the last one. */
	function stepped(from:Float, direction:Int, degrees:Float):Float {
		if (detents.length == 0) return from + direction * degrees;
		var near = 1e-3;
		if (direction > 0) return detents.find(detent -> detent > from + near) ?? from;
		var below = detents.filter(detent -> detent < from - near);
		return below.length == 0 ? from : below[below.length - 1];
	}

	function stepBy(state:AngleDialState, steps:Int, direction:Int):Void {
		for (_ in 0...steps) turnTo(state, stepped(state.value, direction, 1.0));
	}

	/** The angle a key turns the dial to from `from`, or null for a key that does not turn it. */
	function keyTarget(event:UiEvent, from:Float):Null<Float> {
		var arrow = event.modifiers.contains(UiModifier.Shift) ? 0.1 : 1.0;
		return switch event.key {
			case UiKey.Left, UiKey.Down: stepped(from, -1, arrow);
			case UiKey.Right, UiKey.Up: stepped(from, 1, arrow);
			case UiKey.PageDown: stepped(from, -1, PageDegrees);
			case UiKey.PageUp: stepped(from, 1, PageDegrees);
			case UiKey.Home: minimum;
			case UiKey.End: maximum;
			default: null;
		};
	}

	function listenToPointer(node:RenderNode, state:AngleDialState):Void {
		node.on(UiEventKind.PointerDown, event -> {
			var pointer = pointerAt(node, event);
			if (!enabled || event.button != 0 || pointer == null || !gestures.begin(event)) return;
			event.capturePointer();
			state.startDrag(pointer.angle);
			// The needle goes to the pointer, unless Shift asks for a fine adjustment from where it is.
			if (pointer.steady && !fine(event)) drag(state, event, deltaAngle(state.position, pointer.angle));
			event.preventDefault();
		});
		var follow = (event:UiEvent) -> {
			var pointer = pointerAt(node, event);
			if (!state.dragging || !enabled || pointer == null) return;
			var turn = deltaAngle(state.pointerAngle, pointer.angle);
			// Followed near the centre too, where it turns nothing: a pointer that crosses it does not swing the dial around.
			state.pointerAngle = pointer.angle;
			if (pointer.steady) drag(state, event, fine(event) ? turn * 0.1 : turn);
		};
		node.on(UiEventKind.PointerMove, follow);
		node.on(UiEventKind.PointerUp, event -> {
			// The release of any button ends the pointer's capture, and with it the drag.
			if (!state.dragging) return;
			follow(event);
			state.dragging = false;
			gestures.commit();
		});
		node.on(UiEventKind.PointerCancel, _ -> {
			if (!state.dragging) return;
			state.dragging = false;
			// The caller may give the value it had before the drag, which is then no new one for the state to adopt.
			if (gestures.cancel()) state.value = state.dragStart;
		});
	}

	/** Whether Shift makes this drag finer rather than snapping it. */
	function fine(event:UiEvent):Bool
		return snap == 0.0 && event.modifiers.contains(UiModifier.Shift);

	/**
	 * Turns a drag by `turn` degrees. The drag adds up its own position, so small moves still carry the value from one snapped
	 * or accepted angle to the next.
	 */
	function drag(state:AngleDialState, event:UiEvent, turn:Float):Void {
		state.position = bounded(state.position + turn);
		var snapping = snap > 0.0 && event.modifiers.contains(UiModifier.Shift);
		var asked = snapping ? bounded((state.position / snap).round() * snap) : state.position;
		if (asked == state.asked) return;
		state.asked = asked;
		report(state, asked);
	}

	/** The direction of the pointer from the centre, and whether it is far enough from it to be `steady`; null before layout. */
	static function pointerAt(node:RenderNode, event:UiEvent):Null<{angle:Float, steady:Bool}> {
		var geometry = RenderNode.latest(node).resolved;
		if (geometry == null) return null;
		var point = geometry.viewportToLayout(event.x, event.y);
		var x = point.x - geometry.x - geometry.width * 0.5;
		var y = point.y - geometry.y - geometry.height * 0.5;
		return {angle: Math.atan2(x, -y) * 180.0 / Float.PI, steady: x * x + y * y > DeadRadius * DeadRadius};
	}

	function paint(canvas:Canvas, geometry:ResolvedLayoutItem, tokens:ThemeTokens, angle:Float):Void {
		var face = DialFace(geometry.width * 0.5, geometry.height * 0.5);
		if (face.radius <= 0.0) return;
		var ink = enabled ? tokens.accent : tokens.textDisabled;
		canvas.strokeTransient(face.arc(0.0, 360.0), tokens.borderStrong, 2.0);
		var marks = PathScratch.begin();
		for (hour in 0...12) face.addSpoke(marks, hour * 30.0, -4.0, 0.0);
		canvas.strokeTransient(PathScratch.finish(), tokens.textSecondary, 1.0);
		// The part of the circle within the limits, between its two stops.
		if (minimum != null && maximum != null && maximum - minimum < 360.0) {
			canvas.strokeTransient(face.arc(minimum, maximum - minimum), ink, 2.0);
			face.addSpoke(PathScratch.begin(), minimum, -7.0, 5.0);
			canvas.strokeTransient(PathScratch.finish(), tokens.textPrimary, 2.0);
			face.addSpoke(PathScratch.begin(), maximum, -7.0, 5.0);
			canvas.strokeTransient(PathScratch.finish(), tokens.textPrimary, 2.0);
		}
		// Detents too close together to tell apart would only thicken the ring.
		if (detents.length > 0 && detents.length <= 60) {
			var notches = PathScratch.begin();
			for (detent in detents) face.addSpoke(notches, detent, 0.0, 4.0);
			canvas.strokeTransient(PathScratch.finish(), ink, 2.0);
		}
		if (initial != null) face.dot(canvas, initial, tokens.textPrimary);
		face.addSpoke(PathScratch.begin(), angle, -face.radius, -7.0);
		canvas.strokeTransient(PathScratch.finish(), ink, 3.0);
		canvas.fillRoundedRect(Rect(face.centerX - 3.0, face.centerY - 3.0, 6.0, 6.0), 3.0, ink);
	}
}

/** The ring a dial is drawn on. Distances off it are in pixels, outwards. */
private struct DialFace {
	public final radius:Float;

	public function new(public final centerX:Float, public final centerY:Float) {
		radius = centerX.min(centerY) - 6.0;
	}

	function x(degrees:Float, off:Float):Float
		return centerX + (radius + off) * radians(degrees).sin();

	function y(degrees:Float, off:Float):Float
		return centerY - (radius + off) * radians(degrees).cos();

	static function radians(degrees:Float):Float
		return degrees % 360.0 * Float.PI / 180.0;

	/** The ring from the angle `from` on for `sweep` degrees. */
	public function arc(from:Float, sweep:Float):Path {
		var path = PathScratch.begin().moveTo(x(from, 0.0), y(from, 0.0));
		for (part in 1...49) path.lineTo(x(from + sweep * part / 48.0, 0.0), y(from + sweep * part / 48.0, 0.0));
		return PathScratch.finish();
	}

	/** Adds a line across the ring at `degrees`, from `inner` to `outer` off it, to `path`. */
	public function addSpoke(path:PathBuilder, degrees:Float, inner:Float, outer:Float):PathBuilder
		return path.moveTo(x(degrees, inner), y(degrees, inner)).lineTo(x(degrees, outer), y(degrees, outer));

	/** Fills a dot on the ring at `degrees`. */
	public function dot(canvas:Canvas, degrees:Float, color:Color):Void
		canvas.fillRoundedRect(Rect(x(degrees, 0.0) - 3.0, y(degrees, 0.0) - 3.0, 6.0, 6.0), 3.0, color);
}

/** An angle dial's state while it is mounted: the angle it shows, and the drag or key press under way. */
class AngleDialState implements Observable {
	/** The caller's last value, which only a different value replaces. */
	@:unobservable var given:Float;

	/** The angle before the drag, which a cancelled one goes back to. */
	@:unobservable internal private(set) var dragStart:Float;

	@:unobservable internal var dragging = false;

	/** The direction of the pointer when it was last seen. */
	@:unobservable internal var pointerAngle = 0.0;

	/** How far the pointer has turned the dial; the value may rest elsewhere, where the drag snaps or the caller holds it. */
	@:unobservable internal var position:Float;

	/** The angle the drag reported last. */
	@:unobservable internal var asked:Float;

	@:unobservable internal final keys = SliderKeys();

	internal function new(internal var value:Float) {
		given = value;
		dragStart = value;
		position = value;
		asked = value;
	}

	/** Starts a drag at the angle shown, with the pointer in the direction `angle`. */
	internal function startDrag(angle:Float):Void {
		dragging = true;
		dragStart = value;
		position = value;
		asked = value;
		pointerAngle = angle;
	}

	/** Takes the caller's `value` where it differs from the last one it gave. */
	internal function adopt(value:Float):Void {
		if (value == given) return;
		given = value;
		this.value = value;
	}
}
