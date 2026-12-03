/*
 * Copyright (C)2005-2019 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 * IN THE SOFTWARE.
 */

#if wasm
import runtime.Ryu;
#end
import runtime.NumberText;
import runtime.SystemRandom;

/** Conversions between values and strings, numbers, and types, and the random generator. */
class Std {
	/**
	 * `value` as a string: a string itself, `"null"` for null, a number as Haxe prints it, an object through its
	 * `toString` when it has one.
	 */
	public static inline function string(value:Dynamic):String {
		#if wasm
		if (Std.isOfType(value, Float))
			return Ryu.format(cast value);
		if (Std.isOfType(value, Array))
			return arrayString(cast value);
		#end
		return __std_string(value);
	}

	/** `map` as `Map.toString` prints it, `[key => value, ...]`, or `"null"`. */
	public static function stringifyMap<K, V>(map:Null<Map<K, V>>):String
		return map == null ? "null" : formatMapEntries(map.keys(), map.iterator());

	/** Read both projections before formatting, since an entry's toString can mutate the map. */
	public static function formatMapEntries<K, V>(keys:Iterator<K>, values:Iterator<V>):String {
		var output = new StringBuf();
		output.add("[");
		var first = true;
		while (keys.hasNext()) {
			if (!first)
				output.add(", ");
			first = false;
			var key = Std.string(keys.next());
			output.add(key == null ? "null" : key);
			output.add(" => ");
			var value = Std.string(values.next());
			output.add(value == null ? "null" : value);
		}
		output.add("]");
		return output.toString();
	}

	#if wasm
	/** Arrays print as Haxe's Array.toString does, and as HashLink does here: `[a,b]`. */
	static function arrayString(values:Array<Dynamic>):String {
		var output = new StringBuf();
		output.add("[");
		for (index in 0...values.length) {
			if (index > 0)
				output.add(",");
			output.add(Std.string(values[index]));
		}
		output.add("]");
		return output.toString();
	}
	#end

	/**
	 * `value` truncated toward zero to an `Int`. A value outside the `Int` range, or NaN, gives an unspecified result.
	 */
	public static inline function int(value:Float):Int {
		return __std_int_f64(value);
	}

	/** The integer `value` starts with, as Haxe's: null when it does not start with one. */
	public static inline function parseInt(value:String):Null<Int> {
		return NumberText.parseIntPrefix(value);
	}

	/**
	 * The number `value` starts with, after leading whitespace, as `strtod` reads it (`"2.5px"` gives 2.5), or NaN when
	 * it does not start with one.
	 */
	public static inline function parseFloat(value:String):Float {
		return NumberText.parseFloat(value);
	}

	/**
	 * A pseudo-random `Int` from 0 to `limit - 1`, or 0 when `limit` is not positive. The generator is seeded from the
	 * time and the process when first used; it is not for cryptography.
	 */
	public static inline function random(limit:Int):Int {
		return SystemRandom.next(limit);
	}

	/** Whether `value` is an instance of `type`, a class, interface or enum, or of a type extending it. */
	public static extern function isOfType(value:Dynamic, type:Dynamic):Bool;

	/** `value` as the class or interface `type` when it is an instance of it, else null. */
	public static extern function downcast(value:Dynamic, type:Dynamic):Dynamic;

	/** True only when the runtime class is exactly the requested class. */
	public static extern function isExactType(value:Dynamic, type:Dynamic):Bool;
}
