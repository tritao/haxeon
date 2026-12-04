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

import runtime.NumberText;
import runtime.SystemRandom;
import runtime.ValueText;

/** Conversions between values and strings, numbers, and types, and the random generator. */
class Std {
	/**
	 * `value` as a string, as interpolation gives it: a string itself, `"null"` for null, a number as Haxe prints it, an
	 * object through its `toString` when it has one. It calls `ValueText.of`, which is what `'$value'` compiles to, rather
	 * than interpolating: a compiler older than the interpolation node reads `'$value'` as a call to `Std.string`.
	 */
	public static function string(value:Dynamic):String
		return ValueText.of(value);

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
	 * The number `value` starts with, after leading whitespace, rounded correctly to the nearest double (`"2.5px"` gives
	 * 2.5), or NaN when it does not start with one. Hexadecimal is not read: `"0x10"` gives 0.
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
