package compiler.core;

/**
 * Whether a map has entries, without copying it: Haxeon's maps count their entries, and `keys()` copies the keys out first, even to
 * answer `hasNext()` once. Stock Haxe's maps only iterate.
 */
class Maps {
	public static inline function isEmpty<K, V>(map:Map<K, V>):Bool {
		#if haxeon
		return map.size() == 0;
		#else
		return !map.keys().hasNext();
		#end
	}
}
