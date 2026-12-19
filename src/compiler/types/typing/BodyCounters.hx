package compiler.types.typing;

import compiler.types.typing.LocalGenericFunction.LocalLambdaParts;

/**
 * Numbering of the names a body generates, kept per body so a name depends on its position in its own function. A counter
 * shared by the whole typing run made the name depend on how many other functions were typed before it, which differs
 * between a build that types everything and one that retypes only what changed.
 */
class BodyCounters {
	// Each table is made with its first entry: most bodies generate no names.

	/** Typed lambdas by position and captured bindings: the copies of a switch arm with several patterns capture different locals. */
	var lambdaCache:Null<Map<String, LocalLambdaParts>> = null;

	/** How many variants (see `lambdaCache`) each lambda position has been typed as. */
	var lambdaVariants:Null<Map<String, Int>> = null;

	/** Function adapters (and other generated locals sharing their numbering) already made in each body. */
	var functionAdapters:Null<Map<String, Int>> = null;

	/** Function adapter ordinals already made in each body, keyed by context and normalized source/target signature. */
	var functionAdapterCache:Null<Map<String, Int>> = null;

	/** The temporaries a built-in method call binds its receiver and arguments to (`substr`, an optional argument). */
	var builtinTemporaries:Null<Map<String, Int>> = null;

	public function new() {}

	/** Whether no lambda caches or generated-name counters were recorded: a table is only made for an entry. */
	public function isEmpty():Bool
		return lambdaCache == null && lambdaVariants == null && functionAdapters == null
			&& functionAdapterCache == null && builtinTemporaries == null;

	/** The lambda typed at `key`, if any. */
	public function cachedLambda(key:String):Null<LocalLambdaParts> {
		var cache = lambdaCache;
		return cache == null ? null : cache.get(key);
	}

	public function cacheLambda(key:String, lambda:LocalLambdaParts):Void {
		var cache = lambdaCache;
		if (cache == null)
			lambdaCache = cache = [];
		cache.set(key, lambda);
	}

	/** Passes the lambda cached at `key`, if any, through `map`. */
	public function mapLambda(key:String, map:compiler.types.TypedTypeMap):Void {
		var cached = cachedLambda(key);
		if (cached != null)
			cacheLambda(key, map.mapLambdaParts(cached));
	}

	/**
	 * Adds these counts and lambdas to `target`'s. Each body's names are numbered in one unit, so the keys of two units' counters
	 * do not meet; code typed later outside any unit (a generated helper typed in its origin's context) continues the numbering.
	 */
	public function mergeInto(target:BodyCounters):Void {
		var lambdas = lambdaCache;
		if (lambdas != null)
			for (key => lambda in lambdas)
				target.cacheLambda(key, lambda);
		target.lambdaVariants = raise(lambdaVariants, target.lambdaVariants);
		target.functionAdapters = raise(functionAdapters, target.functionAdapters);
		var adapters = functionAdapterCache;
		if (adapters != null)
			for (key => id in adapters)
				target.cacheFunctionAdapter(key, id);
		target.builtinTemporaries = raise(builtinTemporaries, target.builtinTemporaries);
	}

	/**
	 * Adds these counts and lambdas, of a body typed once (`GenericBody`), to `target`'s for the function made from it: each key
	 * names the body, so `copy` renames it, and the lambdas are copied as `copy` makes them.
	 */
	public function replayInto(target:BodyCounters, copy:compiler.types.TypedTypeMap):Void {
		var lambdas = lambdaCache;
		if (lambdas != null)
			for (key => lambda in lambdas)
				target.cacheLambda(copy.name(key), copy.mapLambdaParts(lambda));
		target.lambdaVariants = raise(renamed(lambdaVariants, copy), target.lambdaVariants);
		target.functionAdapters = raise(renamed(functionAdapters, copy), target.functionAdapters);
		target.builtinTemporaries = raise(renamed(builtinTemporaries, copy), target.builtinTemporaries);
	}

	static function renamed(counts:Null<Map<String, Int>>, copy:compiler.types.TypedTypeMap):Null<Map<String, Int>>
		return counts == null ? null : [for (key => count in counts) copy.name(key) => count];

	/** `target` with each of `counts` raised to at least its count there: made for the first count. */
	static function raise(counts:Null<Map<String, Int>>, target:Null<Map<String, Int>>):Null<Map<String, Int>> {
		if (counts == null)
			return target;
		var raised:Map<String, Int> = target == null ? [] : target;
		for (key => count in counts) {
			var known = raised.get(key);
			if (known == null || known < count)
				raised.set(key, count);
		}
		return raised;
	}

	/** The next variant number of the lambda at `lambdaKey`: 0 for its first typing. */
	public function nextLambdaVariant(lambdaKey:String):Int {
		var counts = lambdaVariants;
		if (counts == null)
			lambdaVariants = counts = [];
		return next(counts, lambdaKey);
	}

	/** The next function adapter number in body `context`. */
	public function nextFunctionAdapter(context:String):Int {
		var counts = functionAdapters;
		if (counts == null)
			functionAdapters = counts = [];
		return next(counts, context);
	}

	/** The function adapter number `nextFunctionAdapter` will give next in body `context`, without taking it. */
	public function peekFunctionAdapter(context:String):Int {
		var counts = functionAdapters, count = counts == null ? null : counts.get(context);
		return count == null ? 0 : count;
	}

	/** The cached function adapter ordinal for `key`, if one was already generated in this body. */
	public function cachedFunctionAdapter(key:String):Null<Int> {
		var cache = functionAdapterCache;
		return cache == null ? null : cache.get(key);
	}

	/** Records `adapterId` as the generated function adapter for `key` in this body. */
	public function cacheFunctionAdapter(key:String, adapterId:Int):Void {
		var cache = functionAdapterCache;
		if (cache == null)
			functionAdapterCache = cache = [];
		cache.set(key, adapterId);
	}

	/** The next number of a built-in method call's temporaries in body `context`. */
	public function nextBuiltinTemporary(context:String):Int {
		var counts = builtinTemporaries;
		if (counts == null)
			builtinTemporaries = counts = [];
		return next(counts, context);
	}

	static function next(counts:Map<String, Int>, key:String):Int {
		var count = counts.get(key), id = count == null ? 0 : count;
		counts.set(key, id + 1);
		return id;
	}
}
