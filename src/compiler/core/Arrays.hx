package compiler.core;

/**
 * Arrays allocated at their final size. A comprehension like `[for (_ in blocks) false]` pushes its elements one by one and so
 * copies the array each time it grows; these allocate once.
 */
class Arrays {
	public static function ints(count:Int, value:Int):Array<Int> {
		var result:Array<Int> = [];
		result.resize(count);
		for (index in 0...count)
			result[index] = value;
		return result;
	}

	/**
	 * `list` in an array with room for `roomFor` its length, for a list kept between builds: one that grew has room for up to half as
	 * many entries again.
	 */
	public static function fitted<T>(list:Array<T>):Array<T> {
		var count = list.length;
		if (count == 0)
			return [];
		// A copy has room for exactly its length, so it is taken at the length to leave room for, any entry filling the rest.
		var filler = list[0];
		for (_ in count...roomFor(count))
			list.push(filler);
		var made = list.copy();
		made.truncate(count);
		return made;
	}

	/** How many entries `fitted` leaves room for in a list of `count`. */
	public static inline function roomFor(count:Int):Int
		return count + (count >> 5) + 8;

	public static function bools(count:Int, value:Bool):Array<Bool> {
		var result:Array<Bool> = [];
		result.resize(count);
		for (index in 0...count)
			result[index] = value;
		return result;
	}

	/**
	 * `count` references to the same read-only `list`: per-index lists that start out shared and empty, and are replaced by a list
	 * of their own on first use. The type keeps every list read-only; only the code that replaces them writes.
	 */
	public static function shared(count:Int,
			list:std.collections.ReadonlyArray<Int>):Array<std.collections.ReadonlyArray<Int>>
		return [for (_ in 0...count) list];
}
