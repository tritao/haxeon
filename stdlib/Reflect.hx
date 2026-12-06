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
#if !wasm
@:hlNative("haxeon_runtime", "__reflect_compare")
internal extern function reflectCompare(left:Dynamic, right:Dynamic):Int;
#else

@:hlNative("haxeon_runtime", "__reflect_is_enum")
internal extern function reflectIsEnum(value:Dynamic):Bool;

/**
 * HashLink's `hl_dyn_compare` order: null first, strings bytewise, numbers by value, and
 * `0xAABBCCDD` (HashLink's invalid-comparison result) for NaN or mismatched primitive kinds.
 * HashLink orders distinct objects by address, which Wasm does not expose; they compare as 1.
 */
function reflectCompare(left:Dynamic, right:Dynamic):Int {
	if (reflectIsEnum(left) || reflectIsEnum(right))
		return DynamicOrder.INVALID;
	if (left == null)
		return right == null ? 0 : -1;
	if (right == null)
		return 1;
	if ((left is String) || (right is String)) {
		if (!(left is String) || !(right is String))
			return DynamicOrder.INVALID;
		// Typed as strings, Reflect.compare lowers to the bytewise string comparison intrinsic.
		var leftText:String = left, rightText:String = right;
		var order = Reflect.compare(leftText, rightText);
		return order < 0 ? -1 : order > 0 ? 1 : 0;
	}
	if (isInteger(left) && isInteger(right)) {
		// A UInt64 past the Int64 range orders above every Int64; two of them order as their bits do.
		var leftHigh = isHighUnsigned(left), rightHigh = isHighUnsigned(right);
		if (leftHigh != rightHigh)
			return leftHigh ? 1 : -1;
		var order = haxe.Int64.compare(integerValue(left), integerValue(right));
		return order == 0 ? 0 : order > 0 ? 1 : -1;
	}
	var leftNumber = isInteger(left) || (left is Float),
		rightNumber = isInteger(right) || (right is Float);
	if (leftNumber || rightNumber) {
		if (!leftNumber || !rightNumber)
			return DynamicOrder.INVALID;
		var leftValue = numberValue(left), rightValue = numberValue(right);
		return leftValue == rightValue ? 0 : leftValue > rightValue ? 1 : leftValue < rightValue
			? -1 : DynamicOrder.INVALID;
	}
	if ((left is Bool) || (right is Bool)) {
		if (!(left is Bool) || !(right is Bool))
			return DynamicOrder.INVALID;
		var leftValue:Bool = left, rightValue:Bool = right;
		return leftValue == rightValue ? 0 : leftValue ? 1 : -1;
	}
	return left == right ? 0 : 1;
}

/** Whether `value` is a boxed Int, Int64 or UInt64, which compare with each other exactly. */
function isInteger(value:Dynamic):Bool
	return (value is Int) || (value is haxe.Int64) || (value is UInt64);

/** Whether `value` is a boxed UInt64 past the Int64 range, whose bits are a negative Int64. */
function isHighUnsigned(value:Dynamic):Bool
	return (value is UInt64) && integerValue(value) < 0;

/** A boxed Int as an Int64, or a boxed Int64 or UInt64 as the Int64 of its bits. */
function integerValue(value:Dynamic):haxe.Int64 {
	if (value is Int) {
		var integer:Int = value;
		return integer;
	}
	return value;
}

/** A boxed Int, Int64, UInt64 or Float as a Float; Wasm boxes keep the kinds apart. */
function numberValue(value:Dynamic):Float {
	if (value is UInt64) {
		// A cast converts a UInt64 to a Float as unsigned, which no implicit conversion does: it can round.
		var unsigned:UInt64 = value, number:Float = cast unsigned;
		return number;
	}
	if (isInteger(value))
		return haxe.Int64.toFloat(integerValue(value));
	return value;
}

private class DynamicOrder {
	public static inline var INVALID = 0xAABBCCDD;
}
#end

@:hlNative("std", "fun_compare")
internal extern function reflectCompareMethods(left:Dynamic, right:Dynamic):Bool;

/** Haxe's `Reflect`, over `runtime.DynamicAccess`, which the compiler itself calls for Dynamic fields. */
class Reflect {
	/** A shallow copy of the anonymous object `object`, with the same fields and values; null for null. */
	public static inline function copy(object:Dynamic):Dynamic
		return runtime.DynamicAccess.copy(object);

	/**
	 * The value of the field `field` of `object`, or null when it has none. A string's or an array's `length`, and a
	 * string's methods, are fields too.
	 */
	public static inline function field(object:Dynamic, field:String):Dynamic
		return runtime.DynamicAccess.field(object, field);

	/** Sets the field `field` of `object` to `value`, adding it to an anonymous object that lacks it. */
	public static inline function setField(object:Dynamic, field:String, value:Dynamic):Void
		runtime.DynamicAccess.setField(object, field, value);

	/** Whether `object` has the field `field`. */
	public static inline function hasField(object:Dynamic, field:String):Bool
		return runtime.DynamicAccess.hasField(object, field);

	/** Removes a field from a dynamic object; returns false when it was absent. */
	public static inline function deleteField(object:Dynamic, field:String):Bool
		return runtime.DynamicAccess.deleteField(object, field);

	/** The names of the fields of `object`: an anonymous object's, or an instance's own variables. */
	public static inline function fields(object:Dynamic):Array<String>
		return runtime.DynamicAccess.fields(object);

	/** Whether `value` is a function. */
	public static inline function isFunction(value:Dynamic):Bool
		return runtime.DynamicAccess.isFunction(value);

	/**
	 * Whether `value` is an object: an anonymous object, a class instance, an array, an enum value or a class; not a string,
	 * a number, a `Bool` or a function.
	 */
	public static inline function isObject(value:Dynamic):Bool
		return __reflect_is_object(value);

	/**
	 * Compares `left` and `right`, numbers by value and strings by their code units: negative when `left` is less, 0 when
	 * equal, positive when greater. Enum values have no order: comparing one gives a value that is not 0.
	 */
	public static inline function compare(left:Dynamic, right:Dynamic):Int
		return reflectCompare(left, right);

	/** Whether `left` and `right` are the same function: the same method of the same object, or the same closure. */
	public static inline function compareMethods(left:Dynamic, right:Dynamic):Bool
		return reflectCompareMethods(left, right);
}
