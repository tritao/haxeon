package haxeon.ui.widgets.controls;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.State;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleRule;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.ThemeRules;
import haxeon.ui.theme.ThemeTokens;
import std.reactive.ReactiveRuntime;

/**
 * Read-only progress indicator painted from a normalized numeric range. Its fields are observable: setting `value` or
 * `mode` reruns the bar's scope.
 */
class ProgressBar implements Component implements Observable {
	/** The style type of ProgressBar's nodes, "progress-bar". */
	public static final WidgetType = new StyleType("progress-bar");

	/** The theme's rules for progress bars, over its tokens. */
	public static final Rules:Array<StyleRule> = [
		ThemeRules.rule(ThemeRules.select(WidgetType), [
			StyleValue.colorToken(StyleProperty.ProgressTrackColor, \ThemeTokens.surfaceSunken),
			StyleValue.colorToken(StyleProperty.ProgressFillColor, \ThemeTokens.accent)
		])
	];

	/**
	 * Identifies the bar among its siblings, so its animation carries on across rebuilds: required, and never empty.
	 */
	public final key:String;

	/** What is in progress, which assistive technology announces. */
	public final label:Null<String>;

	/** How far the work has got, between `minimum` and `maximum`; ignored while `mode` is `Indeterminate`. */
	public final value:Float;

	/** The value of no progress. */
	public final minimum:Float;

	/** The value of complete progress: greater than `minimum`. */
	public final maximum:Float;

	/** The caller's style: the fields it assigns, over the theme's bar (`ThemeTokens.progressWidth`, `progressThickness`). */
	public final style:Null<LayoutStyle>;

	/** Whether the bar shows how far the work has got, or only that it is under way; `Determinate` by default. */
	public final mode:ProgressMode;
	/** Seconds used when a determinate value changes; zero disables interpolation. */
	public final animationDuration:Float;

	/**
	 * A bar showing `value` between `minimum` and `maximum`, clamped into that range. Throws when `key` is empty, a
	 * number is not finite, or the range is empty.
	 */
	public function new(key:String,
			value:Float,
			minimum:Float = 0.0,
			maximum:Float = 1.0,
			?label:String,
			?style:LayoutStyle,
			mode:ProgressMode = ProgressMode.Determinate,
			animationDuration:Float = 0.22) {
		if (key == null || key.isEmpty() || !finite(value)
			|| !finite(minimum) || !finite(maximum)
			|| maximum <= minimum) throw new Exception("Progress values and range are invalid");
		this.key = key;
		this.label = label;
		this.value = value.clamp(minimum, maximum);
		this.minimum = minimum;
		this.maximum = maximum;
		this.style = style;
		this.mode = mode;
		this.animationDuration = animationDuration;
	}

	public function scopeKey():String return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is ProgressBar)) return false;
		var other:ProgressBar = cast previous;
		return key == other.key && label == other.label && value == other.value && minimum == other.minimum
			&& maximum == other.maximum && mode == other.mode && animationDuration == other.animationDuration
			&& style == other.style;
	}

	public function body(context:BuildContext):ViewRoot return buildControl(context, context.rootId("progress"));


	function buildControl(context:BuildContext, nodeId:haxeon.ui.core.WidgetId):RenderNode {
		var style = defaultStyle(context.theme.tokens).overriddenBy(this.style);
		var identity = new StyleIdentity(WidgetType, key, key);
		var computed = context.resolveStyled(nodeId, identity, style);
		var node = context.createResolvedNode(nodeId, LayoutVisualKind.Custom, computed.toNodeStyle());
		context.applyStyled(node, identity, computed);
		var indeterminate = mode == ProgressMode.Indeterminate;
		var semantics = new Semantics(AccessibilityRole.ProgressBar,
			label,
			indeterminate ? "Indeterminate" : '$value');
		semantics.states = indeterminate ? AccessibilityState.Busy : AccessibilityState.ReadOnly;
		if (!indeterminate) {
			semantics.numericValue = value;
			semantics.numericMinimum = minimum;
			semantics.numericMaximum = maximum;
		}
		node.semantics = semantics;
		var fraction = (value - minimum) / (maximum - minimum);
		var stored:State<ProgressPainter> = context.resourceState(node.id,
			() -> new ProgressPainter(context.animations, fraction),
			(painter:ProgressPainter) -> painter.dispose());
		var painter:ProgressPainter = cast stored.value;
		painter.configure(mode, fraction, animationDuration, context.environment.reducedMotion);
		node.onPaint((canvas, geometry) -> {
			var liveStyle:haxeon.ui.style.ComputedStyle = cast node.computedStyle;
			painter.paint(canvas,
				geometry,
				liveStyle.getColor(StyleProperty.ProgressTrackColor),
				liveStyle.getColor(StyleProperty.ProgressFillColor));
		});
		return node;
	}

	static function defaultStyle(tokens:haxeon.ui.theme.ThemeTokens):LayoutStyle {
		var result = new LayoutStyle {
			width = LayoutAxis.fixed(tokens.progressWidth),
			height = LayoutAxis.fixed(tokens.progressThickness)
		};
		result.radiusTopLeft = result.radiusTopRight = tokens.progressThickness / 2;
		result.radiusBottomLeft = result.radiusBottomRight = tokens.progressThickness / 2;
		return result;
	}

	static inline function finite(value:Float):Bool return value == value && value - value == 0.0;
}

/** Visual and semantic behavior of a progress indicator. */
enum ProgressMode implements Hashable {
	/** The bar fills to the share of the work done. */
	Determinate;

	/** An animated bar for work whose amount is unknown; with reduced motion it holds still. */
	Indeterminate;
}

/** Retained animation state and drawing for determinate and indeterminate progress. */
internal class ProgressPainter implements Disposable {
	final scheduler:AnimationScheduler;
	final tween:AnimationController;
	final loop:LoopAnimation;
	final loopToken:Animation;
	var loopRegistration:Null<AnimationHandle>;
	var target:Float;
	var mode:ProgressMode;
	var reducedMotion:Bool;

	public function new(scheduler:AnimationScheduler, fraction:Float) {
		this.scheduler = scheduler;
		target = fraction.clamp(0.0, 1.0);
		tween = new AnimationController(scheduler);
		tween.play(target, target, 0.0);
		loop = new LoopAnimation(0.85);
		loopToken = loop;
		loopRegistration = null;
		mode = ProgressMode.Determinate;
		reducedMotion = false;
	}

	/** Sets what the bar shows from a build, which does not depend on the animation it starts. */
	public function configure(nextMode:ProgressMode, fraction:Float, duration:Float, reduceMotion:Bool):Void
		ReactiveRuntime.withoutTracking(() -> apply(nextMode, fraction, duration, reduceMotion));

	function apply(nextMode:ProgressMode, fraction:Float, duration:Float, reduceMotion:Bool):Void {
		var previousMode = mode;
		mode = nextMode;
		reducedMotion = reduceMotion;
		if (mode == ProgressMode.Indeterminate) {
			tween.stop();
			if (reducedMotion)
				stopLoop();
			else if (loopRegistration == null || !loopRegistration.active)
				loopRegistration = scheduler.track(loopToken);
			return;
		}
		stopLoop();
		var next = fraction.clamp(0.0, 1.0);
		if (reduceMotion) {
			target = next;
			if (tween.value != next)
				tween.play(next, next, 0.0);
			return;
		}
		if (next == target && previousMode == ProgressMode.Determinate) {
			if (tween.value != next && !tween.isScheduled()) {
				if (duration <= 0.0)
					tween.play(next, next, 0.0);
				else
					tween.play(tween.value, next, duration, Easing.EaseOut);
			}
			return;
		}
		target = next;
		if (duration <= 0.0)
			tween.play(next, next, 0.0);
		else
			tween.play(tween.value, next, duration, Easing.EaseOut);
	}

	public function paint(canvas:Canvas, geometry:ResolvedLayoutItem,
			track:Color, fill:Color):Void {
		canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width, geometry.height), track);
		if (mode == ProgressMode.Determinate) {
			canvas.fillRectIfPositive(new Rect(0.0, 0.0, geometry.width * tween.value,
				geometry.height), fill);
			return;
		}
		var segment = geometry.width * 0.32;
		var start = reducedMotion
			? (geometry.width - segment) * 0.5 : loop.phase * (geometry.width + segment) - segment;
		var left = start.max(0.0);
		var right = geometry.width.min(start + segment);
		canvas.fillRectIfPositive(new Rect(left, 0.0, right - left, geometry.height), fill);
	}

	public function dispose():Void {
		tween.stop();
		stopLoop();
	}

	function stopLoop():Void {
		if (loopRegistration != null)
			loopRegistration.cancel();
		loopRegistration = null;
	}
}
