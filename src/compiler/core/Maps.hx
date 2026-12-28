package compiler.core;

/**
 * Map cardinality without copying entries: a map counts its entries, and `keys()` copies the keys out first, even to answer
 * `hasNext()` once.
 */
class Maps {
	public static inline function size<K, V>(map:Map<K, V>):Int
		return map.size();

	public static inline function isEmpty<K, V>(map:Map<K, V>):Bool
		return map.size() == 0;
}
