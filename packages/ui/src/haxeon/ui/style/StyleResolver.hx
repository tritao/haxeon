package haxeon.ui.style;

import haxeon.Hashing;
import std.reactive.Signal;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.IntNodeMap;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.animation.Animation;
import haxeon.ui.animation.AnimationController;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleProperty.StylePropertyBase;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.widgets.layout.Padding;

/** Deterministic framework/inheritance/theme/application/scoped/state/local cascade. */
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
	var youngCache:IntNodeMap<Array<StyleResolverCacheEntry>>;
	var oldCache:IntNodeMap<Array<StyleResolverCacheEntry>>;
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
	var tokens:haxeon.ui.theme.ThemeTokens = new haxeon.ui.theme.ThemeTokens();
	var tokensRevision = 0;
	var cachedTokens:Null<haxeon.ui.theme.ThemeTokens> = null;
	var cachedTokensRevision = -2;
	var hasTransitions = false;
	var hasIdentityRules = false;

	static final LocalGroup1:Int = haxeon.Diff.bit(\LayoutStyle.width)
		| haxeon.Diff.bit(\LayoutStyle.height)
		| haxeon.Diff.bit(\LayoutStyle.direction)
		| haxeon.Diff.bit(\LayoutStyle.childAlignX)
		| haxeon.Diff.bit(\LayoutStyle.childAlignY)
		| haxeon.Diff.bit(\LayoutStyle.childDistribution)
		| haxeon.Diff.bit(\LayoutStyle.padding)
		| haxeon.Diff.bit(\LayoutStyle.childGap)
		| haxeon.Diff.bit(\LayoutStyle.background);
	static final LocalGroup2:Int = haxeon.Diff.bit(\LayoutStyle.radiusTopLeft)
		| haxeon.Diff.bit(\LayoutStyle.radiusTopRight)
		| haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft)
		| haxeon.Diff.bit(\LayoutStyle.radiusBottomRight)
		| haxeon.Diff.bit(\LayoutStyle.clipHorizontal)
		| haxeon.Diff.bit(\LayoutStyle.clipVertical)
		| haxeon.Diff.bit(\LayoutStyle.visible)
		| haxeon.Diff.bit(\LayoutStyle.clipToParent)
		| haxeon.Diff.bit(\LayoutStyle.overlay);
	static final LocalGroup3:Int = haxeon.Diff.bit(\LayoutStyle.aspectRatio)
		| haxeon.Diff.bit(\LayoutStyle.positioning)
		| haxeon.Diff.bit(\LayoutStyle.wrapMode)
		| haxeon.Diff.bit(\LayoutStyle.rowGap)
		| haxeon.Diff.bit(\LayoutStyle.columnGap)
		| haxeon.Diff.bit(\LayoutStyle.alignSelf)
		| haxeon.Diff.bit(\LayoutStyle.positionX)
		| haxeon.Diff.bit(\LayoutStyle.positionY)
		| haxeon.Diff.bit(\LayoutStyle.zIndex);
	static final LocalGroup4:Int = haxeon.Diff.bit(\LayoutStyle.transform)
		| haxeon.Diff.bit(\LayoutStyle.transformOriginX)
		| haxeon.Diff.bit(\LayoutStyle.transformOriginY);
	static final LocalAllGroups:Int = LocalGroup1 | LocalGroup2 | LocalGroup3 | LocalGroup4;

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
		youngCache = new IntNodeMap(256);
		oldCache = new IntNodeMap(256);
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
		animatedValues.clear();
		targets.clear();
	}

	public function resolve(target:StyleTarget, ?parent:ComputedStyle,
			?theme:StyleSheet, ?application:StyleSheet, ?local:LayoutStyle,
			?environment:StyleEnvironment, ?localTextColor:Color, ?scoped:StyleScope):ComputedStyle {
		if (target == null)
			throw new Exception("Style resolution requires a target");
		resolutionCount++;

		keepCacheFor(theme, application, environment);
		var useIdentity = identityMatters(target.key, target.id, theme, application, scoped);
		var selectorHash = useIdentity ? target.selectorHash : target.unkeyedHash;
		var localHash = local == null || local.assigned == 0 ? 0 : localFingerprint(local);
		var cacheFingerprint = mix(mix(mix(selectorHash, target.states.rawValue),
			parent == null ? 0 : parent.inheritedHash()), localHash);
		cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);
		if (scoped != null) cacheFingerprint = mix(cacheFingerprint, scoped.hash);

		var youngBucket = youngCache.get(cacheFingerprint);
		if (youngBucket != null) {
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			for (index in 0...youngBucket.length) {
				var entry = youngBucket[index];
				if (entry.identityKeyed == useIdentity
					&& (useIdentity ? entry.target.sameSelector(target)
					: matchesUnkeyed(entry.target, target.widgetType, target.classes))
					&& entry.states == target.states
					&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
					&& (entry.scoped == scoped || StyleScope.same(entry.scoped, scoped))
					&& (local == null || local.assigned == 0 ? !entry.hasLocal
					: entry.hasLocal && local.assigned == entry.local.assigned
					&& sameLayoutStyle(local, entry.local))) {
					if (entry.transitions == null || transitionsSettled(entry.transitions)) {
						cacheHitCount++;
						return entry.style;
					}
					// Its transitions have moved on since it was stored; the cascade below replaces it once they settle.
					removeEntry(youngCache, cacheFingerprint, youngBucket, index);
					youngCacheCount--;
					return resolveMiss(target, cacheFingerprint, useIdentity, parent, theme, application, local,
						environment, localTextColor, scoped);
				}
			}
		}
		if (oldCacheCount > 0) {
			var oldBucket = oldCache.get(cacheFingerprint);
			if (oldBucket != null) {
				for (index in 0...oldBucket.length) {
					var entry = oldBucket[index];
					if (entry.identityKeyed == useIdentity
						&& (useIdentity ? entry.target.sameSelector(target)
						: matchesUnkeyed(entry.target, target.widgetType, target.classes))
						&& entry.states == target.states
						&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
						&& (entry.scoped == scoped || StyleScope.same(entry.scoped, scoped))
						&& (local == null || local.assigned == 0 ? !entry.hasLocal
						: entry.hasLocal && local.assigned == entry.local.assigned
						&& sameLayoutStyle(local, entry.local))) {
						var settled = entry.transitions == null || transitionsSettled(entry.transitions);
						removeEntry(oldCache, cacheFingerprint, oldBucket, index);
						oldCacheCount--;
						if (settled) {
							storeEntry(cacheFingerprint, entry);
							cacheHitCount++;
							return entry.style;
						}
						break;
					}
				}
			}
		}
		return resolveMiss(target, cacheFingerprint, useIdentity, parent, theme, application, local, environment,
			localTextColor, scoped);
	}

	/**
	 * Resolves `identity` in `states` without allocating a `StyleTarget` on cache hits; only a cache miss constructs one.
	 */
	public function resolveIdentity(identity:StyleIdentity, states:StyleState, ?parent:ComputedStyle,
			?theme:StyleSheet, ?application:StyleSheet, ?local:LayoutStyle,
			?environment:StyleEnvironment, ?localTextColor:Color, ?scoped:StyleScope):ComputedStyle {
		resolutionCount++;

		keepCacheFor(theme, application, environment);
		var useIdentity = identityMatters(identity.key, identity.id, theme, application, scoped);
		var selectorHash = useIdentity
			? StyleTarget.computeSelectorHash(identity.type, identity.key, identity.id, identity.classes)
			: unkeyedHash(identity.type, identity.classes);
		var localHash = local == null || local.assigned == 0 ? 0 : localFingerprint(local);
		var cacheFingerprint = mix(mix(mix(selectorHash, states.rawValue),
			parent == null ? 0 : parent.inheritedHash()), localHash);
		cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);
		if (scoped != null) cacheFingerprint = mix(cacheFingerprint, scoped.hash);

		var youngBucket = youngCache.get(cacheFingerprint);
		if (youngBucket != null) {
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			for (index in 0...youngBucket.length) {
				var entry = youngBucket[index];
				if (entry.identityKeyed == useIdentity
					&& (useIdentity
					? entry.target.matchesIdentity(identity.type, identity.key, identity.id, identity.classes)
					: matchesUnkeyed(entry.target, identity.type, identity.classes))
					&& entry.states == states
					&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
					&& (entry.scoped == scoped || StyleScope.same(entry.scoped, scoped))
					&& (local == null || local.assigned == 0 ? !entry.hasLocal
					: entry.hasLocal && local.assigned == entry.local.assigned
					&& sameLayoutStyle(local, entry.local))) {
					if (entry.transitions == null || transitionsSettled(entry.transitions)) {
						cacheHitCount++;
						return entry.style;
					}
					// Its transitions have moved on since it was stored; the cascade below replaces it once they settle.
					removeEntry(youngCache, cacheFingerprint, youngBucket, index);
					youngCacheCount--;
					var target = StyleTarget.ofIdentity(identity, states);
					return resolveMiss(target, cacheFingerprint, useIdentity, parent, theme, application, local,
						environment, localTextColor, scoped);
				}
			}
		}
		if (oldCacheCount > 0) {
			var oldBucket = oldCache.get(cacheFingerprint);
			if (oldBucket != null) {
				for (index in 0...oldBucket.length) {
					var entry = oldBucket[index];
					if (entry.identityKeyed == useIdentity
						&& (useIdentity
						? entry.target.matchesIdentity(identity.type, identity.key, identity.id, identity.classes)
						: matchesUnkeyed(entry.target, identity.type, identity.classes))
						&& entry.states == states
						&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
						&& (entry.scoped == scoped || StyleScope.same(entry.scoped, scoped))
						&& (local == null || local.assigned == 0 ? !entry.hasLocal
						: entry.hasLocal && local.assigned == entry.local.assigned
						&& sameLayoutStyle(local, entry.local))) {
						var settled = entry.transitions == null || transitionsSettled(entry.transitions);
						removeEntry(oldCache, cacheFingerprint, oldBucket, index);
						oldCacheCount--;
						if (settled) {
							storeEntry(cacheFingerprint, entry);
							cacheHitCount++;
							return entry.style;
						}
						break;
					}
				}
			}
		}
		var target = StyleTarget.ofIdentity(identity, states);
		return resolveMiss(target, cacheFingerprint, useIdentity, parent, theme, application, local, environment,
			localTextColor, scoped);
	}

	/**
	 * Resolves `identity` in `states` with a non-null `local` style passed by value, avoiding heap-boxing
	 * `LayoutStyle` on cache hits.
	 */
	internal function resolveIdentityLocal(identity:StyleIdentity, states:StyleState, parent:Null<ComputedStyle>,
			theme:Null<StyleSheet>, application:Null<StyleSheet>, local:LayoutStyle,
			environment:Null<StyleEnvironment>, ?localTextColor:Color, ?scoped:StyleScope):ComputedStyle {
		resolutionCount++;

		keepCacheFor(theme, application, environment);
		var useIdentity = identityMatters(identity.key, identity.id, theme, application, scoped);
		var selectorHash = useIdentity
			? StyleTarget.computeSelectorHash(identity.type, identity.key, identity.id, identity.classes)
			: unkeyedHash(identity.type, identity.classes);
		var hasLocal = local.assigned != 0;
		var localHash = hasLocal ? localFingerprint(local) : 0;
		var cacheFingerprint = mix(mix(mix(selectorHash, states.rawValue),
			parent == null ? 0 : parent.inheritedHash()), localHash);
		cacheFingerprint = colorFingerprint(cacheFingerprint, localTextColor);
		if (scoped != null) cacheFingerprint = mix(cacheFingerprint, scoped.hash);

		var youngBucket = youngCache.get(cacheFingerprint);
		if (youngBucket != null) {
			// Matched here rather than by a method of the entry: a local style passed as an argument would be boxed.
			for (index in 0...youngBucket.length) {
				var entry = youngBucket[index];
				if (entry.identityKeyed == useIdentity
					&& (useIdentity
					? entry.target.matchesIdentity(identity.type, identity.key, identity.id, identity.classes)
					: matchesUnkeyed(entry.target, identity.type, identity.classes))
					&& entry.states == states
					&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
					&& (entry.scoped == scoped || StyleScope.same(entry.scoped, scoped))
					&& (!hasLocal ? !entry.hasLocal
					: entry.hasLocal && local.assigned == entry.local.assigned
					&& sameLayoutStyle(local, entry.local))) {
					if (entry.transitions == null || transitionsSettled(entry.transitions)) {
						cacheHitCount++;
						return entry.style;
					}
					// Its transitions have moved on since it was stored; the cascade below replaces it once they settle.
					removeEntry(youngCache, cacheFingerprint, youngBucket, index);
					youngCacheCount--;
					var target = StyleTarget.ofIdentity(identity, states);
					return resolveMiss(target, cacheFingerprint, useIdentity, parent, theme, application, local,
						environment, localTextColor, scoped);
				}
			}
		}
		if (oldCacheCount > 0) {
			var oldBucket = oldCache.get(cacheFingerprint);
			if (oldBucket != null) {
				for (index in 0...oldBucket.length) {
					var entry = oldBucket[index];
					if (entry.identityKeyed == useIdentity
						&& (useIdentity
						? entry.target.matchesIdentity(identity.type, identity.key, identity.id, identity.classes)
						: matchesUnkeyed(entry.target, identity.type, identity.classes))
						&& entry.states == states
						&& entry.localTextColor == localTextColor && sameInherited(entry.parent, parent)
						&& (entry.scoped == scoped || StyleScope.same(entry.scoped, scoped))
						&& (!hasLocal ? !entry.hasLocal
						: entry.hasLocal && local.assigned == entry.local.assigned
						&& sameLayoutStyle(local, entry.local))) {
						var settled = entry.transitions == null || transitionsSettled(entry.transitions);
						removeEntry(oldCache, cacheFingerprint, oldBucket, index);
						oldCacheCount--;
						if (settled) {
							storeEntry(cacheFingerprint, entry);
							cacheHitCount++;
							return entry.style;
						}
						break;
					}
				}
			}
		}
		var target = StyleTarget.ofIdentity(identity, states);
		return resolveMiss(target, cacheFingerprint, useIdentity, parent, theme, application, local, environment,
			localTextColor, scoped);
	}

	function resolveMiss(target:StyleTarget, cacheFingerprint:Int, identityKeyed:Bool, parent:Null<ComputedStyle>,
			theme:Null<StyleSheet>, application:Null<StyleSheet>, local:Null<LayoutStyle>,
			environment:Null<StyleEnvironment>, localTextColor:Null<Color>, scoped:Null<StyleScope>):ComputedStyle {
		cacheMissCount++;

		var result = defaultStyle.edit();
		result.tokens = tokens;

		if (parent != null)
			for (property in ComputedStyle.inheritedProperties())
				if (parent.has(property))
					result.inherit(parent, property);

		applySheet(result, target, theme, false, "theme", environment);
		applySheet(result, target, application, false, "application", environment);
		applyScoped(result, target, scoped, false, environment, false);
		var ownsBackground = StyleRule.assignsBackground(local);
		applySheet(result, target, theme, true, "theme-state", environment, ownsBackground);
		applySheet(result, target, application, true, "application-state", environment, ownsBackground);
		applyScoped(result, target, scoped, true, environment, ownsBackground);
		applyLocal(result, local);
		var transitions = applyTransitions(result, target, theme, application, scoped);
		if (localTextColor != null) result.setColor(StyleProperty.TextColor, localTextColor, LocalTextSource);
		var style = result.build();
		// A style caught mid-animation depends on scheduler time and is not kept.
		if (transitions == null || transitions.settled) {
			var entry = new StyleResolverCacheEntry(target, target.states, parent, style, localTextColor, transitions,
				identityKeyed, scoped);
			if (local != null && local.assigned != 0) entry.keepLocal(local);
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

	static function removeEntry(cache:IntNodeMap<Array<StyleResolverCacheEntry>>, fingerprint:Int,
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

	/** Whether `key` or `id` can affect resolution under the current sheets and transitions. */
	inline function identityMatters(key:Null<String>, id:Null<String>,
			theme:Null<StyleSheet>, application:Null<StyleSheet>, scoped:Null<StyleScope>):Bool {
		return if (scoped == null) sheetIdentityMatters(key, id, theme, application)
			else sheetIdentityMatters(key, id, theme, application) || scopedIdentityMatters(key, id, scoped);
	}

	inline function sheetIdentityMatters(key:Null<String>, id:Null<String>,
			theme:Null<StyleSheet>, application:Null<StyleSheet>):Bool {
		if (hasTransitions) return true;
		if (!hasIdentityRules) return false;
		if (key != null && ((theme != null && theme.referencesKey(key))
			|| (application != null && application.referencesKey(key)))) return true;
		if (id != null && ((theme != null && theme.referencesId(id))
			|| (application != null && application.referencesId(id)))) return true;
		return false;
	}

	function scopedIdentityMatters(key:Null<String>, id:Null<String>, scoped:StyleScope):Bool {
		if (scheduler != null && scoped.hasTransitions) return true;
		if (!scoped.hasIdentityRules) return false;
		return (key != null && scoped.referencesKey(key)) || (id != null && scoped.referencesId(id));
	}

	static inline function unkeyedHash(widgetType:String, classes:Array<String>):Int {
		if (classes.length == 0) {
			var hash = Hashing.mix(-2128831035, Hashing.hash(widgetType));
			return (hash * 31 + 3) * 16777619;
		}
		return StyleTarget.computeUnkeyedHash(widgetType, classes);
	}

	static inline function matchesUnkeyed(target:StyleTarget, type:String, classes:Array<String>):Bool
		return target.widgetType == type
			&& (target.classes == classes || target.matchesUnkeyedIdentity(type, classes));

	/** Starts the cache over when the sheets differ from those its styles were resolved against. */
	inline function keepCacheFor(theme:Null<StyleSheet>, application:Null<StyleSheet>,
			environment:Null<StyleEnvironment>):Void {
		var themeIdentity = theme == null ? -1 : theme.identity;
		var themeRevision = theme == null ? -1 : theme.revision;
		var applicationIdentity = application == null ? -1 : application.identity;
		var applicationRevision = application == null ? -1 : application.revision;
		var environmentIdentity = environment == null ? -1 : environment.identity;
		var environmentRevision = environment == null ? -1 : environment.revision;
		if (themeIdentity != cachedThemeIdentity || themeRevision != cachedThemeRevision
			|| applicationIdentity != cachedApplicationIdentity || applicationRevision != cachedApplicationRevision
			|| environmentIdentity != cachedEnvironmentIdentity || environmentRevision != cachedEnvironmentRevision
			|| tokens != cachedTokens || tokensRevision != cachedTokensRevision) {
			resetCacheFor(theme, application, themeIdentity, themeRevision,
				applicationIdentity, applicationRevision, environmentIdentity, environmentRevision);
		}
	}

	function resetCacheFor(theme:Null<StyleSheet>, application:Null<StyleSheet>,
			themeIdentity:Int, themeRevision:Int, applicationIdentity:Int, applicationRevision:Int,
			environmentIdentity:Int, environmentRevision:Int):Void {
		clearCache();
		hasTransitions = scheduler != null
			&& ((theme != null && theme.transitions.length != 0)
			|| (application != null && application.transitions.length != 0));
		hasIdentityRules = (theme != null && theme.hasIdentityRules())
			|| (application != null && application.hasIdentityRules());
		cachedThemeIdentity = themeIdentity;
		cachedThemeRevision = themeRevision;
		cachedApplicationIdentity = applicationIdentity;
		cachedApplicationRevision = applicationRevision;
		cachedEnvironmentIdentity = environmentIdentity;
		cachedEnvironmentRevision = environmentRevision;
		cachedTokens = tokens;
		cachedTokensRevision = tokensRevision;
	}

	/**
	 * Resolves declarations of theme tokens against `tokens` from now on. `revision` changes when a token the sheets
	 * refer to does; either change drops the cached styles.
	 */
	public function useTokens(tokens:haxeon.ui.theme.ThemeTokens, revision:Int):Void {
		if (tokens == null) throw new Exception("Style resolution requires theme tokens");
		this.tokens = tokens;
		tokensRevision = revision;
	}

	/** Hashes only the assigned fields of `local`, avoiding full-struct hashing on sparse local styles. */
	static function localFingerprint(local:LayoutStyle):Int {
		var fields = local.assigned;
		if (fields == 0) return 0;
		if ((fields & ~LocalAllGroups) != 0) return haxeon.Diff.fingerprint(local);
		var hash = mix(17, fields);
		if ((fields & LocalGroup1) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.width)) != 0) hash = mix(hash, Hashing.hash(local.width));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.height)) != 0) hash = mix(hash, Hashing.hash(local.height));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.direction)) != 0) hash = mix(hash,
				Hashing.hash(local.direction));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childAlignX)) != 0) hash = mix(hash,
				Hashing.hash(local.childAlignX));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childAlignY)) != 0) hash = mix(hash,
				Hashing.hash(local.childAlignY));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childDistribution)) != 0) hash = mix(hash,
				Hashing.hash(local.childDistribution));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.padding)) != 0) hash = mix(hash, Hashing.hash(local.padding));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childGap)) != 0) hash = mix(hash, Hashing.hash(local.childGap));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.background)) != 0) hash = mix(hash,
				Hashing.hash(local.background));
		}
		if ((fields & LocalGroup2) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusTopLeft)) != 0) hash = mix(hash,
				Hashing.hash(local.radiusTopLeft));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusTopRight)) != 0) hash = mix(hash,
				Hashing.hash(local.radiusTopRight));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft)) != 0) hash = mix(hash,
				Hashing.hash(local.radiusBottomLeft));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusBottomRight)) != 0) hash = mix(hash,
				Hashing.hash(local.radiusBottomRight));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.clipHorizontal)) != 0) hash = mix(hash,
				local.clipHorizontal ? 1 : 0);
			if ((fields & haxeon.Diff.bit(\LayoutStyle.clipVertical)) != 0) hash = mix(hash,
				local.clipVertical ? 1 : 0);
			if ((fields & haxeon.Diff.bit(\LayoutStyle.visible)) != 0) hash = mix(hash, local.visible ? 1 : 0);
			if ((fields & haxeon.Diff.bit(\LayoutStyle.clipToParent)) != 0) hash = mix(hash,
				local.clipToParent ? 1 : 0);
			if ((fields & haxeon.Diff.bit(\LayoutStyle.overlay)) != 0) hash = mix(hash, local.overlay ? 1 : 0);
		}
		if ((fields & LocalGroup3) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.aspectRatio)) != 0) hash = mix(hash,
				Hashing.hash(local.aspectRatio));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.positioning)) != 0) hash = mix(hash,
				Hashing.hash(local.positioning));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.wrapMode)) != 0) hash = mix(hash, Hashing.hash(local.wrapMode));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.rowGap)) != 0) hash = mix(hash, Hashing.hash(local.rowGap));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.columnGap)) != 0) hash = mix(hash,
				Hashing.hash(local.columnGap));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.alignSelf)) != 0) hash = mix(hash,
				Hashing.hash(local.alignSelf));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.positionX)) != 0) hash = mix(hash,
				Hashing.hash(local.positionX));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.positionY)) != 0) hash = mix(hash,
				Hashing.hash(local.positionY));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.zIndex)) != 0) hash = mix(hash, local.zIndex);
		}
		if ((fields & LocalGroup4) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.transform)) != 0) hash = mix(hash,
				Hashing.hash(local.transform));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.transformOriginX)) != 0) hash = mix(hash,
				Hashing.hash(local.transformOriginX));
			if ((fields & haxeon.Diff.bit(\LayoutStyle.transformOriginY)) != 0) hash = mix(hash,
				Hashing.hash(local.transformOriginY));
		}
		return hash;
	}

	static inline function colorFingerprint(seed:Int, value:Null<Color>):Int
		return mix(seed, value == null ? 0 : Hashing.hash(value));

	static inline function mix(seed:Int, value:Int):Int
		return seed * 31 + value;

	static inline function sameExactly(left:Float, right:Float):Bool
		return left == right ? (left != 0.0 || 1.0 / left == 1.0 / right) : (left != left && right != right);

	static inline function sameColor(a:Color, b:Color):Bool
		return sameExactly(a.red, b.red) && sameExactly(a.green, b.green)
			&& sameExactly(a.blue, b.blue) && sameExactly(a.alpha, b.alpha);

	static inline function sameAxis(a:LayoutAxis, b:LayoutAxis):Bool
		return a.sizing == b.sizing && sameExactly(a.value, b.value) && sameExactly(a.min, b.min)
			&& sameExactly(a.max, b.max) && sameExactly(a.growWeight, b.growWeight);

	static inline function sameInsets(a:Insets, b:Insets):Bool
		return sameExactly(a.left, b.left) && sameExactly(a.top, b.top)
			&& sameExactly(a.right, b.right) && sameExactly(a.bottom, b.bottom);

	static inline function sameTransform(a:Transform2D, b:Transform2D):Bool
		return sameExactly(a.a, b.a) && sameExactly(a.b, b.b) && sameExactly(a.c, b.c)
			&& sameExactly(a.d, b.d) && sameExactly(a.tx, b.tx) && sameExactly(a.ty, b.ty);

	static function sameLayoutStyle(a:LayoutStyle, b:LayoutStyle):Bool {
		var fields = a.assigned;
		if (fields != b.assigned) return false;
		if (fields == 0) return true;
		if ((fields & ~LocalAllGroups) != 0) return haxeon.Diff.mask(a, b) == 0;
		if ((fields & LocalGroup1) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.width)) != 0 && !sameAxis(a.width, b.width)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.height)) != 0 && !sameAxis(a.height, b.height)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.direction)) != 0 && a.direction != b.direction) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childAlignX)) != 0
				&& a.childAlignX != b.childAlignX) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childAlignY)) != 0
				&& a.childAlignY != b.childAlignY) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childDistribution)) != 0
				&& a.childDistribution != b.childDistribution) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.padding)) != 0
				&& !sameInsets(a.padding, b.padding)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.childGap)) != 0
				&& !sameExactly(a.childGap, b.childGap)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.background)) != 0
				&& !sameColor(a.background, b.background)) return false;
		}
		if ((fields & LocalGroup2) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusTopLeft)) != 0
				&& !sameExactly(a.radiusTopLeft, b.radiusTopLeft)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusTopRight)) != 0
				&& !sameExactly(a.radiusTopRight, b.radiusTopRight)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft)) != 0
				&& !sameExactly(a.radiusBottomLeft, b.radiusBottomLeft)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.radiusBottomRight)) != 0
				&& !sameExactly(a.radiusBottomRight, b.radiusBottomRight)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.clipHorizontal)) != 0
				&& a.clipHorizontal != b.clipHorizontal) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.clipVertical)) != 0
				&& a.clipVertical != b.clipVertical) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.visible)) != 0 && a.visible != b.visible) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.clipToParent)) != 0
				&& a.clipToParent != b.clipToParent) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.overlay)) != 0 && a.overlay != b.overlay) return false;
		}
		if ((fields & LocalGroup3) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.aspectRatio)) != 0
				&& !sameExactly(a.aspectRatio, b.aspectRatio)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.positioning)) != 0
				&& a.positioning != b.positioning) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.wrapMode)) != 0 && a.wrapMode != b.wrapMode) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.rowGap)) != 0 && !sameExactly(a.rowGap, b.rowGap)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.columnGap)) != 0
				&& !sameExactly(a.columnGap, b.columnGap)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.alignSelf)) != 0 && a.alignSelf != b.alignSelf) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.positionX)) != 0
				&& !sameExactly(a.positionX, b.positionX)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.positionY)) != 0
				&& !sameExactly(a.positionY, b.positionY)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.zIndex)) != 0 && a.zIndex != b.zIndex) return false;
		}
		if ((fields & LocalGroup4) != 0) {
			if ((fields & haxeon.Diff.bit(\LayoutStyle.transform)) != 0
				&& !sameTransform(a.transform, b.transform)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.transformOriginX)) != 0
				&& !sameExactly(a.transformOriginX, b.transformOriginX)) return false;
			if ((fields & haxeon.Diff.bit(\LayoutStyle.transformOriginY)) != 0
				&& !sameExactly(a.transformOriginY, b.transformOriginY)) return false;
		}
		return true;
	}

	/** Whether children of `left` and of `right` inherit the same values from the same sources. */
	static function sameInherited(left:Null<ComputedStyle>, right:Null<ComputedStyle>):Bool {
		if (left == right) return true;
		if (left == null || right == null || left.inheritedHash() != right.inheritedHash()) return false;
		for (property in ComputedStyle.inheritedProperties())
			if (!left.inheritsAlike(right, property)) return false;
		return true;
	}





	/** Applies the scoped sheets, outermost first, so a nearer scope's rules win. */
	function applyScoped(result:StyleBuilder, target:StyleTarget, scoped:Null<StyleScope>, stateRules:Bool,
			environment:Null<StyleEnvironment>, ownsBackground:Bool):Void {
		if (scoped == null) return;
		applyScoped(result, target, scoped.outer, stateRules, environment, ownsBackground);
		applySheet(result, target, scoped.sheet, stateRules, stateRules ? "scoped-state" : "scoped", environment,
			ownsBackground);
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
		var covered = ownsBackground && rule.backgroundOnly();
		var source = rule.sourceIn(layer, covered);
		result.recordMatch(source);
		if (covered) return;
		for (declaration in rule.declarations)
			declaration.applyTo(result, source);
	}

	/**
	 * The LayoutStyle fields applyLocal checks: every style field, unless a new one has no style property yet
	 * (`assigned` is the record of them, not a field to apply).
	 */
	public static var localFieldsHandled(default, null):Int = LocalAllGroups;

	/** Applies the fields the widget's style assigned, over the theme's and stylesheet's rules. */
	function applyLocal(result:StyleBuilder, local:Null<LayoutStyle>):Void {
		if (local == null) return;
		var changed = local.assigned;
		if (changed == 0) return;
		var source = LocalWidgetSource;
		if ((changed & haxeon.Diff.bit(\LayoutStyle.width)) != 0) result.setAxis(StyleProperty.Width, local.width,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.height)) != 0) result.setAxis(StyleProperty.Height, local.height,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.direction)) != 0) result.setDirection(local.direction, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.childAlignX)) != 0) result.setChildAlignX(local.childAlignX,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.childAlignY)) != 0) result.setChildAlignY(local.childAlignY,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.childDistribution)) != 0)
			result.setChildDistribution(local.childDistribution, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.positioning)) != 0) result.setPositioning(local.positioning,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.aspectRatio)) != 0) result.setNumber(StyleProperty.AspectRatio,
			local.aspectRatio, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.wrapMode)) != 0) result.setWrapMode(local.wrapMode, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.rowGap)) != 0) result.setNumber(StyleProperty.RowGap, local.rowGap,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.columnGap)) != 0) result.setNumber(StyleProperty.ColumnGap,
			local.columnGap, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.alignSelf)) != 0) result.setAlignSelf(local.alignSelf, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.positionX)) != 0) result.setNumber(StyleProperty.PositionX,
			local.positionX, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.positionY)) != 0) result.setNumber(StyleProperty.PositionY,
			local.positionY, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.zIndex)) != 0) result.setInteger(StyleProperty.ZIndex, local.zIndex,
			source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.overlay)) != 0) result.setBoolean(StyleProperty.Overlay,
			local.overlay, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.clipToParent)) != 0) result.setBoolean(StyleProperty.ClipToParent,
			local.clipToParent, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.padding)) != 0) result.setInsets(StyleProperty.Padding,
			local.padding, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.childGap)) != 0) result.setNumber(StyleProperty.ChildGap,
			local.childGap, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.background)) != 0) result.setColor(StyleProperty.Background,
			local.background, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.radiusTopLeft)) != 0) result.setNumber(StyleProperty.RadiusTopLeft,
			local.radiusTopLeft, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.radiusTopRight)) != 0)
			result.setNumber(StyleProperty.RadiusTopRight, local.radiusTopRight, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.radiusBottomRight)) != 0)
			result.setNumber(StyleProperty.RadiusBottomRight, local.radiusBottomRight, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.radiusBottomLeft)) != 0)
			result.setNumber(StyleProperty.RadiusBottomLeft, local.radiusBottomLeft, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.clipHorizontal)) != 0)
			result.setBoolean(StyleProperty.ClipHorizontal, local.clipHorizontal, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.clipVertical)) != 0) result.setBoolean(StyleProperty.ClipVertical,
			local.clipVertical, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.visible)) != 0) result.setBoolean(StyleProperty.Visible,
			local.visible, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.transform)) != 0) result.setMatrix(StyleProperty.Transform,
			local.transform, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.transformOriginX)) != 0)
			result.setNumber(StyleProperty.TransformOriginX, local.transformOriginX, source);
		if ((changed & haxeon.Diff.bit(\LayoutStyle.transformOriginY)) != 0)
			result.setNumber(StyleProperty.TransformOriginY, local.transformOriginY, source);
	}


	/**
	 * Applies the running animations of `target`'s transitioned properties, starting one when a target value changed.
	 * Returns the transition keys and target values the result depends on, or null when it depends on none.
	 */
	function applyTransitions(result:StyleBuilder, target:StyleTarget,
			theme:Null<StyleSheet>, application:Null<StyleSheet>,
			scoped:Null<StyleScope>):Null<StyleResolverTransitions> {
		var fn = StyleTransition.applier;
		return fn == null ? null : fn(this, result, target, theme, application, scoped);
	}

	/** Applies each property's transition from the nearest sheet that gives one: a scope's, the application's, the theme's. */
	@:allow(haxeon.ui.style.StyleTransition)
	function applyTransitionsImpl(result:StyleBuilder, target:StyleTarget,
			theme:Null<StyleSheet>, application:Null<StyleSheet>,
			scoped:Null<StyleScope>):Null<StyleResolverTransitions> {
		if (scheduler == null) return null;
		var applied:Null<StyleResolverTransitions> = null;
		var scope = scoped;
		while (scope != null) {
			for (transition in scope.sheet.transitions)
				if (!nearerTransition(transition.property, scoped, scope, null))
					applied = applyOneTransition(result, target, transition, applied);
			scope = scope.outer;
		}
		if (application != null)
			for (transition in application.transitions)
				if (!nearerTransition(transition.property, scoped, null, null))
					applied = applyOneTransition(result, target, transition, applied);
		if (theme != null)
			for (transition in theme.transitions)
				if (!nearerTransition(transition.property, scoped, null, application))
					applied = applyOneTransition(result, target, transition, applied);
		return applied;
	}

	/** Whether a scope nearer than `stop`, or `application` when given, has its own transition for `property`. */
	static function nearerTransition(property:StylePropertyBase, scoped:Null<StyleScope>, stop:Null<StyleScope>,
			application:Null<StyleSheet>):Bool {
		var scope = scoped;
		while (scope != null && scope != stop) {
			if (scope.sheet.transitionFor(property) != null) return true;
			scope = scope.outer;
		}
		return application != null && application.transitionFor(property) != null;
	}

	function applyOneTransition(result:StyleBuilder, target:StyleTarget, transition:StyleTransition,
			applied:Null<StyleResolverTransitions>):Null<StyleResolverTransitions> {
		var property = transition.property;
		if (!property.hasInterpolation || !result.has(property)) return applied;
		var rawNext = result.declaration(property);
		if (rawNext == null) return applied;
		final next:StyleValue = rawNext;
		var key = animationKey(target, property);
		var previousTarget = targets.get(key);
		var animated = animatedValues.get(key);
		if (animated == null) {
			targets.set(key, next);
			animated = new Signal(next);
			animatedValues.set(key, animated);
		} else if (previousTarget == null || !previousTarget.sameAs(next)) {
			targets.set(key, next);
			stop(key);
			if (transition.duration <= 0.0) {
				animated.value = next;
			} else {
				var value = animated;
				var animation = new StyleTransitionAnimation(value.value, next, transition.duration, transition.easing,
					step -> value.value = step, () -> {
						value.value = next;
						activeAnimations.remove(key);
					});
				activeAnimations.set(key, animation);
				if (scheduler != null) scheduler.track(animation);
			}
		}
		result.setDeclaration(animated.value, result.source(property));
		if (applied == null) applied = new StyleResolverTransitions();
		applied.keys.push(key);
		applied.values.push(next);
		applied.signals.push(animated);
		if (activeAnimations.exists(key)) applied.settled = false;
		return applied;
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
	/** Whether this entry was cached with key/ID sensitivity. */
	public final identityKeyed:Bool;
	/** The scoped sheets it was resolved under, or null for none. */
	public final scoped:Null<StyleScope>;
	public var hasLocal(default, null):Bool = false;
	/** The local style when resolved, a copy the caller's later changes leave alone; meaningful when `hasLocal`. */
	public var local(default, null):LayoutStyle = new LayoutStyle();

	public function new(target:StyleTarget, states:StyleState, parent:Null<ComputedStyle>, style:ComputedStyle,
			localTextColor:Null<Color>, transitions:Null<StyleResolverTransitions>, identityKeyed:Bool = false,
			?scoped:StyleScope) {
		this.target = target;
		this.scoped = scoped;
		this.states = states;
		this.parent = parent;
		this.style = style;
		this.localTextColor = localTextColor;
		this.transitions = transitions;
		this.identityKeyed = identityKeyed;
	}

	public function keepLocal(local:LayoutStyle):Void {
		this.local = local;
		hasLocal = true;
	}
}

/** One property transition requested by a stylesheet. */
class StyleTransition {
	/** Lazy applier installed when any `StyleTransition` is created, so apps without transitions prune animation code. */
	@:allow(haxeon.ui.style.StyleResolver)
	static var applier:Null<StyleResolver->StyleBuilder->StyleTarget->Null<StyleSheet>->Null<StyleSheet>->Null<StyleScope>->Null<StyleResolverTransitions>>
		= null;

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
			throw new Exception("Style transitions require a property, duration, and valid easing");
		this.property = property;
		this.duration = duration;
		this.easing = easing;
		if (applier == null)
			applier = (resolver, result, target, theme, application, scoped) -> resolver.applyTransitionsImpl(result,
				target, theme, application, scoped);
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
