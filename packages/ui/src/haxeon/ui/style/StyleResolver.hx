package haxeon.ui.style;

import haxeon.Hashing;
import std.reactive.Signal;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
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
	/** The most computed styles a resolver keeps: two generations of half this each. */
	public static inline var MaxCacheEntries:Int = 8192;
	static inline var GenerationEntries:Int = MaxCacheEntries >> 1;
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
	/*
	 * Two generations bound the cache without dropping every style at once: new and reused entries go to the young one,
	 * and when it is full the old one is dropped and the young one becomes old. An entry used since the last turn is in
	 * the young generation, so only entries unused for a whole generation are dropped.
	 */
	var youngCache:Map<Int, Array<StyleResolverCacheEntry>>;
	var oldCache:Map<Int, Array<StyleResolverCacheEntry>>;
	var youngCacheCount:Int;
	var oldCacheCount:Int;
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
	var needsIdentity = true;

	/** Number of cacheable resolutions served from the computed-style cache. */
	public var cacheHits(get, never):Int;
	/** Number of cacheable resolutions that required a fresh cascade. */
	public var cacheMisses(get, never):Int;
	/** Total number of style resolution calls made by this resolver. */
	public var resolutions(get, never):Int;
	/** Number of entries currently held by this resolver's bounded cache. */
	public var cachedStyleCount(get, never):Int;

	public function new(?scheduler:AnimationScheduler) {
		frameworkSource = new StyleSource("framework", "default", -1,
			"framework");
		var defaultBuilder = new StyleBuilder();
		var defaults = StyleValue.defaults();
		for (property in StyleProperty.all())
			defaultBuilder.setDeclaration(defaults[property.slot], frameworkSource);
		defaultStyle = defaultBuilder.build();
		this.scheduler = scheduler;
		animatedValues = new Map();
		targets = new Map();
		activeAnimations = new Map();
		youngCache = new Map();
		oldCache = new Map();
		youngCacheCount = 0;
		oldCacheCount = 0;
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
		return youngCacheCount + oldCacheCount;

	/** Drops resolved styles while retaining animation state and counters. */
	public function clearCache():Void {
		youngCache.clear();
		oldCache.clear();
		youngCacheCount = 0;
		oldCacheCount = 0;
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

		keepCacheFor(theme, application, environment);
		var selectorHash = needsIdentity ? target.selectorHash : target.unkeyedHash;
		var cacheFingerprint = mix(mix(mix(selectorHash, target.states.rawValue),
			parent == null ? 0 : parent.inheritedHash()), local == null ? 0 : localFingerprint(local));
		cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);

		var found:Null<StyleResolverCacheEntry> = null;
		var foundBucket:Null<Array<StyleResolverCacheEntry>> = null;
		var foundIndex = -1, foundOld = false;
		for (generation in 0...2) {
			var bucket = generation == 0 ? youngCache.get(cacheFingerprint) : oldCache.get(cacheFingerprint);
			if (bucket == null) continue;
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			for (index in 0...bucket.length) {
				var entry = bucket[index];
				if ((needsIdentity ? entry.target.sameSelector(target) : entry.target.sameUnkeyedSelector(target))
					&& entry.states == target.states
					&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
					&& (local == null ? !entry.hasLocal : entry.hasLocal && sameLayoutStyle(local, entry.local))) {
					found = entry;
					foundBucket = bucket;
					foundIndex = index;
					foundOld = generation == 1;
					break;
				}
			}
			if (found != null) break;
		}
		if (found != null) {
			var settled = transitionsSettled(found.transitions);
			if (foundOld) {
				removeEntry(oldCache, cacheFingerprint, foundBucket, foundIndex);
				oldCacheCount--;
				if (settled) storeEntry(cacheFingerprint, found);
			} else if (!settled) {
				// Its transitions have moved on since it was stored; the cascade below replaces it once they settle.
				removeEntry(youngCache, cacheFingerprint, foundBucket, foundIndex);
				youngCacheCount--;
			}
			if (settled) {
				cacheHitCount++;
				return found.style;
			}
		}
		return resolveMiss(target, cacheFingerprint, parent, theme, application, local, environment, localTextColor);
	}

	/**
	 * Resolves `identity` in `states` without allocating a `StyleTarget` on cache hits; only a cache miss constructs one.
	 */
	public function resolveIdentity(identity:StyleIdentity, states:StyleState, ?parent:ComputedStyle,
			?theme:StyleSheet, ?application:StyleSheet, ?local:LayoutStyle,
			?environment:StyleEnvironment, ?localTextColor:Color):ComputedStyle {
		resolutionCount++;

		keepCacheFor(theme, application, environment);
		var selectorHash = needsIdentity
			? StyleTarget.computeSelectorHash(identity.type, identity.key, identity.id, identity.classes, identity.tags)
			: StyleTarget.computeUnkeyedHash(identity.type, identity.classes, identity.tags);
		var cacheFingerprint = mix(mix(mix(selectorHash, states.rawValue),
			parent == null ? 0 : parent.inheritedHash()), local == null ? 0 : localFingerprint(local));
		cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);

		var found:Null<StyleResolverCacheEntry> = null;
		var foundBucket:Null<Array<StyleResolverCacheEntry>> = null;
		var foundIndex = -1, foundOld = false;
		for (generation in 0...2) {
			var bucket = generation == 0 ? youngCache.get(cacheFingerprint) : oldCache.get(cacheFingerprint);
			if (bucket == null) continue;
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			for (index in 0...bucket.length) {
				var entry = bucket[index];
				if ((needsIdentity
					? entry.target.matchesIdentity(identity.type, identity.key, identity.id, identity.classes,
					identity.tags)
					: entry.target.matchesUnkeyedIdentity(identity.type, identity.classes, identity.tags))
					&& entry.states == states
					&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
					&& (local == null ? !entry.hasLocal : entry.hasLocal && sameLayoutStyle(local, entry.local))) {
					found = entry;
					foundBucket = bucket;
					foundIndex = index;
					foundOld = generation == 1;
					break;
				}
			}
			if (found != null) break;
		}
		if (found != null) {
			var settled = transitionsSettled(found.transitions);
			if (foundOld) {
				removeEntry(oldCache, cacheFingerprint, foundBucket, foundIndex);
				oldCacheCount--;
				if (settled) storeEntry(cacheFingerprint, found);
			} else if (!settled) {
				// Its transitions have moved on since it was stored; the cascade below replaces it once they settle.
				removeEntry(youngCache, cacheFingerprint, foundBucket, foundIndex);
				youngCacheCount--;
			}
			if (settled) {
				cacheHitCount++;
				return found.style;
			}
		}
		var target = new StyleTarget(identity.type, identity.key, identity.id, identity.classes, identity.tags, states);
		return resolveMiss(target, cacheFingerprint, parent, theme, application, local, environment, localTextColor);
	}

	internal function resolveIdentityLocal(identity:StyleIdentity, states:StyleState, parent:Null<ComputedStyle>,
			theme:Null<StyleSheet>, application:Null<StyleSheet>, local:LayoutStyle,
			environment:Null<StyleEnvironment>, ?localTextColor:Color):ComputedStyle {
		resolutionCount++;

		keepCacheFor(theme, application, environment);
		var selectorHash = needsIdentity
			? StyleTarget.computeSelectorHash(identity.type, identity.key, identity.id, identity.classes, identity.tags)
			: StyleTarget.computeUnkeyedHash(identity.type, identity.classes, identity.tags);
		var cacheFingerprint = mix(mix(mix(selectorHash, states.rawValue),
			parent == null ? 0 : parent.inheritedHash()), localFingerprint(local));
		cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);

		var found:Null<StyleResolverCacheEntry> = null;
		var foundBucket:Null<Array<StyleResolverCacheEntry>> = null;
		var foundIndex = -1, foundOld = false;
		for (generation in 0...2) {
			var bucket = generation == 0 ? youngCache.get(cacheFingerprint) : oldCache.get(cacheFingerprint);
			if (bucket == null) continue;
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			for (index in 0...bucket.length) {
				var entry = bucket[index];
				if ((needsIdentity
					? entry.target.matchesIdentity(identity.type, identity.key, identity.id, identity.classes,
					identity.tags)
					: entry.target.matchesUnkeyedIdentity(identity.type, identity.classes, identity.tags))
					&& entry.states == states
					&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
					&& entry.hasLocal && sameLayoutStyle(local, entry.local)) {
					found = entry;
					foundBucket = bucket;
					foundIndex = index;
					foundOld = generation == 1;
					break;
				}
			}
			if (found != null) break;
		}
		if (found != null) {
			var settled = transitionsSettled(found.transitions);
			if (foundOld) {
				removeEntry(oldCache, cacheFingerprint, foundBucket, foundIndex);
				oldCacheCount--;
				if (settled) storeEntry(cacheFingerprint, found);
			} else if (!settled) {
				// Its transitions have moved on since it was stored; the cascade below replaces it once they settle.
				removeEntry(youngCache, cacheFingerprint, foundBucket, foundIndex);
				youngCacheCount--;
			}
			if (settled) {
				cacheHitCount++;
				return found.style;
			}
		}
		var target = new StyleTarget(identity.type, identity.key, identity.id, identity.classes, identity.tags, states);
		return resolveMiss(target, cacheFingerprint, parent, theme, application, local, environment, localTextColor);
	}

	function resolveMiss(target:StyleTarget, cacheFingerprint:Int, parent:Null<ComputedStyle>,
			theme:Null<StyleSheet>, application:Null<StyleSheet>, local:Null<LayoutStyle>,
			environment:Null<StyleEnvironment>, localTextColor:Null<Color>):ComputedStyle {
		cacheMissCount++;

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
		var transitions = applyTransitions(result, target, theme, application);
		if (localTextColor != null) result.setColor(StyleProperty.TextColor, localTextColor, LocalTextSource);
		var style = result.build();
		// A style caught mid-animation depends on scheduler time and is not kept.
		if (transitions == null || transitions.settled) {
			var entry = new StyleResolverCacheEntry(target, target.states, parent, style, localTextColor, transitions);
			if (local != null) entry.keepLocal(local);
			storeEntry(cacheFingerprint, entry);
		}
		return style;
	}

	/** Adds `entry` to the young generation, turning the generations first when it is full. */
	function storeEntry(fingerprint:Int, entry:StyleResolverCacheEntry):Void {
		if (youngCacheCount >= GenerationEntries) {
			var dropped = oldCache;
			dropped.clear();
			oldCache = youngCache;
			oldCacheCount = youngCacheCount;
			youngCache = dropped;
			youngCacheCount = 0;
		}
		var bucket = youngCache.get(fingerprint);
		if (bucket == null) {
			bucket = [];
			youngCache.set(fingerprint, bucket);
		}
		bucket.push(entry);
		youngCacheCount++;
	}

	static function removeEntry(cache:Map<Int, Array<StyleResolverCacheEntry>>, fingerprint:Int,
			bucket:Null<Array<StyleResolverCacheEntry>>, index:Int):Void {
		if (bucket == null) return;
		var last = bucket.length - 1;
		bucket[index] = bucket[last];
		bucket.pop();
		if (last == 0)
			cache.remove(fingerprint);
	}

	/**
	 * Whether resolving live would leave transition state as it is and give the cached values: every transitioned
	 * property still has the target value the entry settled on, with no animation running. Reads each value's signal,
	 * as a live resolution does, so what this style is resolved for still rebuilds when a transition starts.
	 */
	function transitionsSettled(transitions:Null<StyleResolverTransitions>):Bool {
		if (transitions == null)
			return true;
		for (index in 0...transitions.keys.length) {
			var key = transitions.keys[index];
			var current = targets.get(key);
			if (current == null || activeAnimations.exists(key) || !current.sameAs(transitions.values[index]))
				return false;
		}
		for (signal in transitions.signals)
			signal.value;
		return true;
	}

	static function usesIdentity(sheet:Null<StyleSheet>):Bool {
		if (sheet == null) return false;
		if (sheet.transitions.length != 0) return true;
		for (rule in sheet.rules)
			if (rule.selector.keyValue != null || rule.selector.idValue != null) return true;
		return false;
	}

	/** Starts the cache over when the sheets differ from those its styles were resolved against. */
	function keepCacheFor(theme:Null<StyleSheet>, application:Null<StyleSheet>,
			environment:Null<StyleEnvironment>):Void {
		var themeIdentity = theme == null ? -1 : theme.identity;
		var themeRevision = theme == null ? -1 : theme.revision;
		var applicationIdentity = application == null ? -1 : application.identity;
		var applicationRevision = application == null ? -1 : application.revision;
		var environmentIdentity = environment == null ? -1 : environment.identity;
		var environmentRevision = environment == null ? -1 : environment.revision;
		if (themeIdentity == cachedThemeIdentity && themeRevision == cachedThemeRevision
			&& applicationIdentity == cachedApplicationIdentity && applicationRevision == cachedApplicationRevision
			&& environmentIdentity == cachedEnvironmentIdentity && environmentRevision == cachedEnvironmentRevision)
			return;
		clearCache();
		needsIdentity = usesIdentity(theme) || usesIdentity(application);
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

	static inline function sameZero(left:Float, right:Float):Bool
		return left != 0.0 || 1.0 / left == 1.0 / right;

	static inline function sameColorZeros(a:Color, b:Color):Bool
		return sameZero(a.red, b.red) && sameZero(a.green, b.green)
			&& sameZero(a.blue, b.blue) && sameZero(a.alpha, b.alpha);

	static inline function sameAxisZeros(a:LayoutAxis, b:LayoutAxis):Bool
		return sameZero(a.value, b.value) && sameZero(a.min, b.min)
			&& sameZero(a.max, b.max) && sameZero(a.growWeight, b.growWeight);

	static function sameLayoutStyle(a:LayoutStyle, b:LayoutStyle):Bool {
		if (haxeon.Diff.mask(a, b) != 0) return false;
		var fields = a.assigned;
		if ((fields & haxeon.Diff.bit(\LayoutStyle.width)) != 0 && !sameAxisZeros(a.width, b.width)) return false;
		if ((fields & haxeon.Diff.bit(\LayoutStyle.height)) != 0 && !sameAxisZeros(a.height, b.height)) return false;
		if ((fields & haxeon.Diff.bit(\LayoutStyle.background)) != 0 && !sameColorZeros(a.background, b.background))
			return false;
		if ((fields & haxeon.Diff.bit(\LayoutStyle.padding)) != 0) {
			var p = a.padding, q = b.padding;
			if (!sameZero(p.left, q.left) || !sameZero(p.top, q.top)
				|| !sameZero(p.right, q.right) || !sameZero(p.bottom, q.bottom)) return false;
		}
		if ((fields & haxeon.Diff.bit(\LayoutStyle.transform)) != 0) {
			var m = a.transform, n = b.transform;
			if (!sameZero(m.a, n.a) || !sameZero(m.b, n.b) || !sameZero(m.c, n.c)
				|| !sameZero(m.d, n.d) || !sameZero(m.tx, n.tx) || !sameZero(m.ty, n.ty)) return false;
		}
		return true;
	}

	/** Whether children of `left` and of `right` inherit the same values from the same sources. */
	static function sameInherited(left:Null<ComputedStyle>, right:Null<ComputedStyle>):Bool {
		if (left == right) return true;
		if (left == null || right == null || left.inheritedHash() != right.inheritedHash()) return false;
		for (property in StyleProperty.all())
			if (property.inherited && !left.inheritsAlike(right, property)) return false;
		return true;
	}





	function applySheet(result:StyleBuilder, target:StyleTarget, sheet:Null<StyleSheet>,
			stateRules:Bool, layer:String, environment:Null<StyleEnvironment>, ownsBackground:Bool = false):Void {
		if (sheet == null || sheet.isEmpty())
			return;
		var typed = sheet.rulesForType(target.widgetType);
		var wildcards = sheet.anyTypeRules();
		var hasTyped = typed != null && typed.length > 0;
		var hasWildcards = wildcards.length > 0;
		if (!hasTyped && !hasWildcards)
			return;
		// Most controls match zero or one rule per layer. Only competing rules require a sort.
		var first:Null<StyleRule> = null;
		var matches:Null<Array<StyleRule>> = null;
		if (!hasWildcards) {
			// Common case (e.g. Theme.light()): iterate type-specific rules directly in sheet order.
			if (typed != null) {
				for (rule in typed) {
					if (!ruleApplies(rule, target, stateRules, environment, ownsBackground)) continue;
					if (first == null) first = rule;
					else if (matches == null) matches = [first, rule];
					else matches.push(rule);
				}
			}
		} else if (!hasTyped) {
			for (rule in wildcards) {
				if (!ruleApplies(rule, target, stateRules, environment, ownsBackground)) continue;
				if (first == null) first = rule;
				else if (matches == null) matches = [first, rule];
				else matches.push(rule);
			}
		} else if (typed != null) {
			// Merge-walk typed and wildcard rules by original sheet order so cascade order is preserved.
			var typedIndex = 0;
			var wildcardIndex = 0;
			var typedLen = typed.length;
			var wildcardLen = wildcards.length;
			while (typedIndex < typedLen || wildcardIndex < wildcardLen) {
				var rule:StyleRule;
				if (wildcardIndex >= wildcardLen
					|| (typedIndex < typedLen && typed[typedIndex].order < wildcards[wildcardIndex].order)) {
					rule = typed[typedIndex];
					typedIndex++;
				} else {
					rule = wildcards[wildcardIndex];
					wildcardIndex++;
				}
				if (!ruleApplies(rule, target, stateRules, environment, ownsBackground)) continue;
				if (first == null) first = rule;
				else if (matches == null) matches = [first, rule];
				else matches.push(rule);
			}
		}
		if (matches == null) {
			if (first != null) applyRule(result, first, layer, ownsBackground);
			return;
		}
		matches.sort((left, right) -> {
			var specificity = left.selector.specificity() - right.selector.specificity();
			return specificity == 0 ? left.order - right.order : specificity;
		});
		for (rule in matches) applyRule(result, rule, layer, ownsBackground);
	}

	static inline function ruleApplies(rule:StyleRule, target:StyleTarget, stateRules:Bool,
			environment:Null<StyleEnvironment>, ownsBackground:Bool):Bool {
		if (rule.selector.hasState() != stateRules) return false;
		// A covered rule can match later without another build. Keep its source in
		// cascade order for inspection, but never apply an inactive declaration.
		if (!target.states.contains(rule.selector.stateMask)
			&& !(ownsBackground && rule.backgroundOnly())) return false;
		return rule.matchesWithoutStates(target, environment);
	}

	static function applyRule(result:StyleBuilder, rule:StyleRule, layer:String, ownsBackground:Bool):Void {
		var source = rule.sourceIn(layer);
		result.recordMatch(source);
		for (declaration in rule.declarations)
			declaration.applyTo(result, source);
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


	/**
	 * Applies the running animations of `target`'s transitioned properties, starting one when a target value changed.
	 * Returns the transition keys and target values the result depends on, or null when it depends on none.
	 */
	function applyTransitions(result:StyleBuilder, target:StyleTarget,
			theme:Null<StyleSheet>, application:Null<StyleSheet>):Null<StyleResolverTransitions> {
		if (scheduler == null) return null;
		if ((theme == null || theme.transitions.length == 0)
			&& (application == null || application.transitions.length == 0)) return null;
		var applied:Null<StyleResolverTransitions> = null;
		for (property in StyleProperty.all()) {
			var transition = transitionFor(property, theme, application);
			if (transition == null || !property.hasInterpolation || !result.has(property)) continue;
			var key = animationKey(target, property);
			var rawNext = result.declaration(property);
			if (rawNext == null) continue;
			final next:StyleValue = rawNext;
			var previousTarget = targets.get(key);
			var animated = animatedValues.get(key);
			if (animated == null) {
				targets.set(key, next);
				animated = new Signal(next);
				animatedValues.set(key, animated);
			} else if (previousTarget == null || !previousTarget.sameAs(next)) {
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
			if (applied == null) applied = new StyleResolverTransitions();
			applied.keys.push(key);
			applied.values.push(next);
			applied.signals.push(animated);
			if (activeAnimations.exists(key)) applied.settled = false;
		}
		return applied;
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

/** The transition state a cached style was resolved against. */
internal class StyleResolverTransitions {
	/** The animation keys of the transitioned properties. */
	public final keys:Array<String>;
	/** The target value of each key when the style was resolved. */
	public final values:Array<StyleValue>;
	/** The animated value of each key, read again on a cache hit as the resolution read it. */
	public final signals:Array<Signal<StyleValue>>;
	/** Whether no animation was running: a style resolved mid-animation is not cached. */
	public var settled:Bool;

	public function new() {
		keys = [];
		values = [];
		signals = [];
		settled = true;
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
	/** The transition state `style` holds for, or null when no transition applies. */
	public final transitions:Null<StyleResolverTransitions>;
	public var hasLocal(default, null):Bool = false;
	/** The local style when resolved, a copy the caller's later changes leave alone; meaningful when `hasLocal`. */
	public var local(default, null):LayoutStyle = new LayoutStyle();

	public function new(target:StyleTarget, states:StyleState, parent:Null<ComputedStyle>, style:ComputedStyle,
			localTextColor:Null<Color>, transitions:Null<StyleResolverTransitions>) {
		this.target = target;
		this.states = states;
		this.parent = parent;
		this.style = style;
		this.localTextColor = localTextColor;
		this.transitions = transitions;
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
