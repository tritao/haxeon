package haxeon.ui.style;

import haxeon.Hashing;
import std.reactive.Signal;

import haxeon.ui.Color;
import haxeon.ui.LayoutStyle;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.widgets.layout.Padding;

/** Deterministic framework/inheritance/theme/application/state/local cascade. */
internal class StyleResolver {
	static inline var MaxCacheEntries:Int = 8192;
	static final LocalTextSource = new StyleSource("local", "text", -1, "local");
	static final LocalWidgetSource = new StyleSource("local", "widget", -1, "local");

	final frameworkSource:StyleSource;
	/**
	 * Every property at its default, from `frameworkSource`: where each resolution starts. A resolution shares its storage
	 * and copies it, at its full size, on its first change.
	 */
	final defaultStyle:ComputedStyle;
	final scheduler:Null<AnimationScheduler>;
	/**
	 * Each transitioning value, as a signal: a resolution reads it, so a transition's step rebuilds only what resolved
	 * that style, and nothing else.
	 */
	final animatedValues:Map<String, Signal<StyleValue>>;
	final targets:Map<String, StyleValue>;
	final activeAnimations:Map<String, StyleTransitionAnimation>;
	final cache:Map<Int, Array<StyleResolverCacheEntry>>;
	var cacheEntryCount:Int;
	var cacheHitCount:Int;
	var cacheMissCount:Int;
	var resolutionCount:Int;

	/**
	 * The sheets the cached styles were resolved against: the theme's, the application's and the environment, each by
	 * identity and revision. A build context resolves against one set at a time, and revisions only grow, so a style
	 * cached for another set is reached again only if that very set comes back; the cache holds the current set's
	 * styles alone, rather than every theme a run has switched through.
	 */
	var cachedThemeIdentity = -2;
	var cachedThemeRevision = -2;
	var cachedApplicationIdentity = -2;
	var cachedApplicationRevision = -2;
	var cachedEnvironmentIdentity = -2;
	var cachedEnvironmentRevision = -2;

	/** Number of cacheable resolutions served from the computed-style cache. */
	public var cacheHits(get, never):Int;
	/** Number of cacheable resolutions that required a fresh cascade. */
	public var cacheMisses(get, never):Int;
	/** Total number of style resolution calls made by this resolver. */
	public var resolutions(get, never):Int;
	/** Number of entries currently held by this resolver's bounded cache. */
	public var cachedStyleCount(get, never):Int;

	public function new(?scheduler:AnimationScheduler) {
		frameworkSource = new StyleSource("framework", "default", -1, "framework");
		var defaultBuilder = new StyleBuilder();
		var defaults = StyleValue.defaults();
		for (property in StyleProperty.all())
			defaultBuilder.setDeclaration(defaults[property.slot], frameworkSource);
		defaultStyle = defaultBuilder.build();
		this.scheduler = scheduler;
		animatedValues = new Map();
		targets = new Map();
		activeAnimations = new Map();
		cache = new Map();
		cacheEntryCount = 0;
		cacheHitCount = 0;
		cacheMissCount = 0;
		resolutionCount = 0;
	}

	function get_cacheHits():Int
		return cacheHitCount;

	function get_cacheMisses():Int
		return cacheMissCount;

	function get_resolutions():Int
		return resolutionCount;

	function get_cachedStyleCount():Int
		return cacheEntryCount;

	/** Drops resolved styles while retaining animation state and counters. */
	public function clearCache():Void {
		cache.clear();
		cacheEntryCount = 0;
	}

	/**
	 * Completes in-flight style transitions immediately and clears their scheduler animations so a live
	 * release neither retains transition closures nor leaves properties stuck mid-transition.
	 */
	public function finishTransitions():Void {
		for (key => animation in activeAnimations) {
			if (scheduler != null)
				scheduler.remove(animation);
			var animated = animatedValues.get(key);
			var target = targets.get(key);
			if (animated != null && target != null)
				animated.value = target;
		}
		activeAnimations.clear();
	}

	public function resolve(target:StyleTarget, ?parent:ComputedStyle,
			?theme:StyleSheet, ?application:StyleSheet, ?local:LayoutStyle,
			?environment:StyleEnvironment, ?localTextColor:Color):ComputedStyle {
		if (target == null)
			throw "Style resolution requires a target";
		resolutionCount++;

		// Transition values depend on scheduler time and must be resolved live. A
		// sheet containing transitions conservatively disables caching for the
		// whole target, while ordinary styles remain pure and cacheable.
		var cacheable = !hasTransitions(theme, application);
		var themeIdentity = theme == null ? -1 : theme.identity;
		var themeRevision = theme == null ? -1 : theme.revision;
		var applicationIdentity = application == null ? -1 : application.identity;
		var applicationRevision = application == null ? -1 : application.revision;
		var environmentIdentity = environment == null ? -1 : environment.identity;
		var environmentRevision = environment == null ? -1 : environment.revision;
		var cacheFingerprint = 0;
		if (cacheable) {
			keepCacheFor(themeIdentity, themeRevision, applicationIdentity, applicationRevision, environmentIdentity,
				environmentRevision);
			cacheFingerprint = mix(mix(mix(target.selectorHash, target.states.rawValue),
				parent == null ? 0 : parent.inheritedHash()), local == null ? 0 : localFingerprint(local));
			cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);
		}
		if (cacheable) {
			var bucket = cache.get(cacheFingerprint);
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			if (bucket != null)
				for (entry in bucket)
					if (entry.target.sameSelector(target) && entry.states == target.states
						&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
						&& (local == null ? !entry.hasLocal : entry.hasLocal && sameLayoutStyle(local, entry.local))) {
						cacheHitCount++;
						return entry.style;
					}
			cacheMissCount++;
		}
		if (cacheable && cacheEntryCount >= MaxCacheEntries) {
			cache.clear();
			cacheEntryCount = 0;
		}

		var result = defaultStyle.edit();

		if (parent != null)
			for (property in StyleProperty.all())
				if (property.inherited && parent.has(property))
					result.inherit(parent, property);

		applySheet(result, target, theme, false, "theme", environment);
		applySheet(result, target, application, false, "application", environment);
		applySheet(result, target, theme, true, "theme-state", environment);
		applySheet(result, target, application, true, "application-state", environment);
		applyLocal(result, local);
		applyTransitions(result, target, theme, application);
		if (localTextColor != null) result.setColor(StyleProperty.TextColor, localTextColor, LocalTextSource);
		var style = result.build();
		if (cacheable) {
			var bucket = cache.get(cacheFingerprint);
			if (bucket == null) {
				bucket = [];
				cache.set(cacheFingerprint, bucket);
			}
			var entry = new StyleResolverCacheEntry(target, target.states, parent, style, localTextColor);
			if (local != null) entry.keepLocal(local);
			bucket.push(entry);
			cacheEntryCount++;
		}
		return style;
	}

	function hasTransitions(theme:Null<StyleSheet>, application:Null<StyleSheet>):Bool
		return (theme != null && theme.transitions.length > 0)
			|| (application != null && application.transitions.length > 0);

	/** Starts the cache over when the sheets differ from those its styles were resolved against. */
	function keepCacheFor(themeIdentity:Int, themeRevision:Int, applicationIdentity:Int, applicationRevision:Int,
			environmentIdentity:Int, environmentRevision:Int):Void {
		if (themeIdentity == cachedThemeIdentity && themeRevision == cachedThemeRevision
			&& applicationIdentity == cachedApplicationIdentity && applicationRevision == cachedApplicationRevision
			&& environmentIdentity == cachedEnvironmentIdentity && environmentRevision == cachedEnvironmentRevision)
			return;
		cache.clear();
		cacheEntryCount = 0;
		cachedThemeIdentity = themeIdentity;
		cachedThemeRevision = themeRevision;
		cachedApplicationIdentity = applicationIdentity;
		cachedApplicationRevision = applicationRevision;
		cachedEnvironmentIdentity = environmentIdentity;
		cachedEnvironmentRevision = environmentRevision;
	}





	/** Uses the compiler-generated fieldwise snapshot fingerprint. */
	static inline function localFingerprint(local:LayoutStyle):Int
		return haxeon.Diff.fingerprint(local);

	static function colorFingerprint(seed:Int, value:Null<Color>):Int
		return mix(seed, value == null ? 0 : Hashing.hash(value));

	static inline function mix(seed:Int, value:Int):Int
		return seed * 31 + value;

	static inline function sameLayoutStyle(left:LayoutStyle, right:LayoutStyle):Bool
		return haxeon.Diff.mask(left, right) == 0;

	/** Whether children of `left` and of `right` inherit the same values from the same sources. */
	static function sameInherited(left:Null<ComputedStyle>, right:Null<ComputedStyle>):Bool {
		if (left == right) return true;
		if (left == null || right == null || left.inheritedHash() != right.inheritedHash()) return false;
		for (property in StyleProperty.all())
			if (property.inherited && !left.inheritsAlike(right, property)) return false;
		return true;
	}





	function applySheet(result:StyleBuilder, target:StyleTarget, sheet:Null<StyleSheet>,
			stateRules:Bool, layer:String, environment:Null<StyleEnvironment>):Void {
		if (sheet == null || sheet.isEmpty())
			return;
		var matches:Array<StyleRule> = [];
		for (rule in sheet.rules)
			if (rule.selector.hasState() == stateRules && rule.matches(target, environment))
				matches.push(rule);
		matches.sort((left, right) -> {
			var specificity = left.selector.specificity() - right.selector.specificity();
			return specificity == 0 ? left.order - right.order : specificity;
		});
		for (rule in matches) {
			var source = rule.sourceIn(layer);
			result.recordMatch(source);
			for (declaration in rule.declarations)
				declaration.applyTo(result, source);
		}
	}

	/**
	 * The LayoutStyle fields the last applyLocal checked: every style field, unless a new one has no style property yet
	 * (`assigned` is the record of them, not a field to apply).
	 */
	public static var localFieldsHandled(default, null):Int = 0;

	/** Applies the fields the widget's style assigned, over the theme's and stylesheet's rules. */
	function applyLocal(result:StyleBuilder, local:Null<LayoutStyle>):Void {
		if (local == null)
			return;
		var source = LocalWidgetSource;
		var changed = local.assigned;
		// `handled` collects every field checked here, for localFieldsHandled.
		var handled = 0, bit = 0;
		bit = haxeon.Diff.bit(\LayoutStyle.width);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setAxis(StyleProperty.Width, local.width, source);
		bit = haxeon.Diff.bit(\LayoutStyle.height);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setAxis(StyleProperty.Height, local.height, source);
		bit = haxeon.Diff.bit(\LayoutStyle.direction);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.direction(local.direction), source);
		bit = haxeon.Diff.bit(\LayoutStyle.childAlignX);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.alignX(local.childAlignX), source);
		bit = haxeon.Diff.bit(\LayoutStyle.childAlignY);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.alignY(local.childAlignY), source);
		bit = haxeon.Diff.bit(\LayoutStyle.childDistribution);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.distribution(local.childDistribution), source);
		bit = haxeon.Diff.bit(\LayoutStyle.positioning);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.positioning(local.positioning), source);
		bit = haxeon.Diff.bit(\LayoutStyle.aspectRatio);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.AspectRatio, local.aspectRatio, source);
		bit = haxeon.Diff.bit(\LayoutStyle.wrapMode);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.wrapMode(local.wrapMode), source);
		bit = haxeon.Diff.bit(\LayoutStyle.rowGap);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.RowGap, local.rowGap, source);
		bit = haxeon.Diff.bit(\LayoutStyle.columnGap);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.ColumnGap, local.columnGap, source);
		bit = haxeon.Diff.bit(\LayoutStyle.alignSelf);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setDeclaration(StyleValue.alignSelf(local.alignSelf), source);
		bit = haxeon.Diff.bit(\LayoutStyle.positionX);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.PositionX, local.positionX, source);
		bit = haxeon.Diff.bit(\LayoutStyle.positionY);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.PositionY, local.positionY, source);
		bit = haxeon.Diff.bit(\LayoutStyle.zIndex);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setInteger(StyleProperty.ZIndex, local.zIndex, source);
		bit = haxeon.Diff.bit(\LayoutStyle.overlay);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setBoolean(StyleProperty.Overlay, local.overlay, source);
		bit = haxeon.Diff.bit(\LayoutStyle.clipToParent);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setBoolean(StyleProperty.ClipToParent, local.clipToParent, source);
		bit = haxeon.Diff.bit(\LayoutStyle.padding);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setInsets(StyleProperty.Padding, local.padding, source);
		bit = haxeon.Diff.bit(\LayoutStyle.childGap);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.ChildGap, local.childGap, source);
		bit = haxeon.Diff.bit(\LayoutStyle.background);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setColor(StyleProperty.Background, local.background, source);
		bit = haxeon.Diff.bit(\LayoutStyle.radiusTopLeft);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.RadiusTopLeft, local.radiusTopLeft, source);
		bit = haxeon.Diff.bit(\LayoutStyle.radiusTopRight);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.RadiusTopRight, local.radiusTopRight, source);
		bit = haxeon.Diff.bit(\LayoutStyle.radiusBottomRight);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.RadiusBottomRight, local.radiusBottomRight, source);
		bit = haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.RadiusBottomLeft, local.radiusBottomLeft, source);
		bit = haxeon.Diff.bit(\LayoutStyle.clipHorizontal);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setBoolean(StyleProperty.ClipHorizontal, local.clipHorizontal, source);
		bit = haxeon.Diff.bit(\LayoutStyle.clipVertical);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setBoolean(StyleProperty.ClipVertical, local.clipVertical, source);
		bit = haxeon.Diff.bit(\LayoutStyle.visible);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setBoolean(StyleProperty.Visible, local.visible, source);
		bit = haxeon.Diff.bit(\LayoutStyle.transform);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setMatrix(StyleProperty.Transform, local.transform, source);
		bit = haxeon.Diff.bit(\LayoutStyle.transformOriginX);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.TransformOriginX, local.transformOriginX, source);
		bit = haxeon.Diff.bit(\LayoutStyle.transformOriginY);
		handled |= bit;
		if ((changed & bit) != 0)
			result.setNumber(StyleProperty.TransformOriginY, local.transformOriginY, source);
		localFieldsHandled = handled;
	}


	function applyTransitions(result:StyleBuilder, target:StyleTarget,
			theme:Null<StyleSheet>, application:Null<StyleSheet>):Void {
		if (scheduler == null) return;
		for (property in StyleProperty.all()) {
			var transition = transitionFor(property, theme, application);
			if (transition == null || !property.hasInterpolation || !result.has(property)) continue;
			var key = animationKey(target, property);
			var next:StyleValue = result.declaration(property);
			var previousTarget = targets.get(key);
			var animated = animatedValues.get(key);
			if (animated == null) {
				targets.set(key, next);
				animated = new Signal(next);
				animatedValues.set(key, animated);
			} else if (!previousTarget.sameAs(next)) {
				targets.set(key, next);
				stop(key);
				var value = animated;
				var animation = new StyleTransitionAnimation(value.value, next, transition.duration, transition.easing,
					step -> value.value = step, () -> {
						value.value = next;
						activeAnimations.remove(key);
					});
				activeAnimations.set(key, animation);
				scheduler.track(animation);
			}
			result.setDeclaration(animated.value, result.source(property));
		}
	}

	function transitionFor(property:StylePropertyBase, theme:Null<StyleSheet>,
			application:Null<StyleSheet>):Null<StyleTransition> {
		var result = application == null ? null : application.transitionFor(property);
		return result == null && theme != null ? theme.transitionFor(property) : result;
	}

	function stop(key:String):Void {
		var active = activeAnimations.get(key);
		if (active != null && scheduler != null) scheduler.remove(active);
		activeAnimations.remove(key);
	}

	static function animationKey(target:StyleTarget, property:StylePropertyBase):String {
		var identity = target.id != null ? target.id : target.key != null ? target.key : target.widgetType;
		return identity + "|" + property.name;
	}

}

/**
 * A cached computed style with what it was resolved from: the target and its states, a parent with the inherited values
 * it was resolved under, a snapshot of the local style, and the local text color.
 */
internal class StyleResolverCacheEntry {
	public final target:StyleTarget;
	public final states:StyleState;
	public final parent:Null<ComputedStyle>;
	public final style:ComputedStyle;
	public final localTextColor:Null<Color>;
	public var hasLocal(default, null):Bool = false;
	/** The local style when resolved, a copy the caller's later changes leave alone; meaningful when `hasLocal`. */
	public var local(default, null):LayoutStyle = new LayoutStyle();

	public function new(target:StyleTarget, states:StyleState, parent:Null<ComputedStyle>, style:ComputedStyle,
			localTextColor:Null<Color>) {
		this.target = target;
		this.states = states;
		this.parent = parent;
		this.style = style;
		this.localTextColor = localTextColor;
	}

	public function keepLocal(local:LayoutStyle):Void {
		this.local = local;
		hasLocal = true;
	}
}

/** One property transition requested by a stylesheet. */
class StyleTransition {
	/** The property animated. */
	public final property:StylePropertyBase;
	/** How long a change takes, in seconds. */
	public final duration:Float;
	/** An `Easing` value: how the change speeds up and slows down. */
	public final easing:Easing;

	/**
	 * A transition; sheets make them with `StyleSheet.transition`. Throws when `duration` is negative or `easing` is
	 * unknown.
	 */
	public function new(property:StylePropertyBase, duration:Float, easing:Easing = Easing.EaseOut) {
		if (property == null || duration < 0.0)
			throw "Style transitions require a property, duration, and valid easing";
		this.property = property;
		this.duration = duration;
		this.easing = easing;
	}
}

/** Scheduler adapter for typed style interpolation. */
internal class StyleTransitionAnimation implements Animation {
	final from:StyleValue;
	final to:StyleValue;
	final duration:Float;
	final easing:Easing;
	final onUpdate:StyleValue->Void;
	final onComplete:Void->Void;
	var elapsed:Float;

	public function new(from:StyleValue, to:StyleValue, duration:Float, easing:Easing,
			@:escaping onUpdate:StyleValue->Void, @:escaping onComplete:Void->Void) {
		this.from = from;
		this.to = to;
		this.duration = duration;
		this.easing = easing;
		this.onUpdate = onUpdate;
		this.onComplete = onComplete;
		elapsed = 0.0;
	}

	public function advance(deltaSeconds:Float):Bool {
		elapsed += deltaSeconds;
		var complete = duration <= 0.0 || elapsed >= duration;
		var amount = complete ? 1.0 : easing.apply(elapsed / duration);
		onUpdate(complete ? to : from.interpolateTo(to, amount));
		if (complete) {
			onComplete();
			return false;
		}
		return true;
	}
}
