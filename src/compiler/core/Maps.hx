package compiler.core;

/**
 * Map cardinality without copying entries: Haxeon's maps count their entries, and `keys()` copies the keys out first, even to
 * answer `hasNext()` once. Stock Haxe's maps only iterate.
 */
@:nullSafety(Strict)
class Maps {
	public static inline function size<K, V>(map:Map<K, V>):Int {
		#if haxeon
		return map.size();
		#else
		var count = 0;
		for (_ in map.keys())
			count++;
		return count;
		#end
	}

	public static inline function isEmpty<K, V>(map:Map<K, V>):Bool {
		#if haxeon
		return map.size() == 0;
		#else
		return !map.keys().hasNext();
		#end
	}
}
