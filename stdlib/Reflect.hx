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
	if (Std.isOfType(left, String) || Std.isOfType(right, String)) {
		if (!Std.isOfType(left, String) || !Std.isOfType(right, String))
			return DynamicOrder.INVALID;
		// Typed as strings, Reflect.compare lowers to the bytewise string comparison intrinsic.
		var leftText:String = left, rightText:String = right;
		var order = Reflect.compare(leftText, rightText);
		return order < 0 ? -1 : order > 0 ? 1 : 0;
	}
	if (Std.isOfType(left, Int) && Std.isOfType(right, Int)) {
		var leftValue:Int = left, rightValue:Int = right;
		return leftValue == rightValue ? 0 : leftValue > rightValue ? 1 : -1;
	}
	var leftNumber = Std.isOfType(left, Int) || Std.isOfType(left, Float),
		rightNumber = Std.isOfType(right, Int) || Std.isOfType(right, Float);
	if (leftNumber || rightNumber) {
		if (!leftNumber || !rightNumber)
			return DynamicOrder.INVALID;
		var leftValue = numberValue(left), rightValue = numberValue(right);
		return leftValue == rightValue ? 0 : leftValue > rightValue ? 1 : leftValue < rightValue
			? -1 : DynamicOrder.INVALID;
	}
	if (Std.isOfType(left, Bool) || Std.isOfType(right, Bool)) {
		if (!Std.isOfType(left, Bool) || !Std.isOfType(right, Bool))
			return DynamicOrder.INVALID;
		var leftValue:Bool = left, rightValue:Bool = right;
		return leftValue == rightValue ? 0 : leftValue ? 1 : -1;
	}
	return left == right ? 0 : 1;
}

/** A boxed Int or Float as a Float; Wasm boxes keep the two kinds apart. */
function numberValue(value:Dynamic):Float {
	if (Std.isOfType(value, Int)) {
		var integer:Int = value;
		return integer;
	}
	return value;
}

private class DynamicOrder {
	public static inline var INVALID = 0xAABBCCDD;
}
#end

@:hlNative("std", "fun_compare")
internal extern function reflectCompareMethods(left:Dynamic, right:Dynamic):Bool;

#if !wasm
@:hlNative("haxeon_runtime", "__reflect_field")
internal extern function reflectField(object:Dynamic, field:String):Dynamic;

internal inline function reflectSetField(object:Dynamic, field:String, value:Dynamic):Void
	__reflect_set_field(object, field, value);

@:hlNative("haxeon_runtime", "__reflect_has_field")
internal extern function reflectHasField(object:Dynamic, field:String):Bool;

@:hlNative("haxeon_runtime", "__reflect_delete_field")
internal extern function reflectDeleteField(object:Dynamic, field:String):Bool;

@:hlNative("haxeon_runtime", "__reflect_field_count")
internal extern function reflectFieldCount(object:Dynamic):Int;

@:hlNative("haxeon_runtime", "__reflect_field_name")
internal extern function reflectFieldName(object:Dynamic, index:Int):String;
#else
@:hlNative("haxeon_runtime", "__reflect_object_copy")
internal extern function reflectObjectCopy(object:Dynamic):Dynamic;

// Wasm has no runtime field lookup: dynamic objects are runtime.DynamicObject, and the compiler
// generates the __reflect_object_* functions from compiled class and anonymous record layouts.

@:hlNative("haxeon_runtime", "__reflect_object_field")
internal extern function reflectObjectField(object:Dynamic, field:String):Dynamic;

@:hlNative("haxeon_runtime", "__reflect_object_set_field")
internal extern function reflectObjectSetField(object:Dynamic, field:String, value:Dynamic):Bool;

@:hlNative("haxeon_runtime", "__reflect_object_delete_field")
internal extern function reflectObjectDeleteField(object:Dynamic, field:String):Bool;

@:hlNative("haxeon_runtime", "__reflect_object_field_count")
internal extern function reflectObjectFieldCount(object:Dynamic):Int;

@:hlNative("haxeon_runtime", "__reflect_object_field_name")
internal extern function reflectObjectFieldName(object:Dynamic, index:Int):String;

internal function reflectField(object:Dynamic, field:String):Dynamic {
	var dynamicObject = runtime.DynamicObject.of(object);
	return dynamicObject == null ? reflectObjectField(object, field) : dynamicObject.get(field);
}

internal function reflectSetField(object:Dynamic, field:String, value:Dynamic):Void {
	var dynamicObject = runtime.DynamicObject.of(object);
	if (dynamicObject != null)
		dynamicObject.set(field, value);
	else if (!reflectObjectSetField(object, field, value))
		throw 'Reflect.setField cannot add field "$field" to a typed object on Wasm';
}

internal function reflectHasField(object:Dynamic, field:String):Bool {
	var dynamicObject = runtime.DynamicObject.of(object);
	if (dynamicObject != null)
		return dynamicObject.has(field);
	for (index in 0...reflectObjectFieldCount(object))
		if (reflectObjectFieldName(object, index) == field)
			return true;
	return false;
}

/** Compiled class and anonymous record layouts are fixed on Wasm: only dynamic objects lose fields, and a typed object's field is reset. */
function reflectDeleteField(object:Dynamic, field:String):Bool {
	var dynamicObject = runtime.DynamicObject.of(object);
	return dynamicObject == null ? reflectObjectDeleteField(object, field) : dynamicObject.remove(field);
}

internal function reflectFieldCount(object:Dynamic):Int {
	var dynamicObject = runtime.DynamicObject.of(object);
	return dynamicObject == null ? reflectObjectFieldCount(object) : dynamicObject.count();
}

internal function reflectFieldName(object:Dynamic, index:Int):String {
	var dynamicObject = runtime.DynamicObject.of(object);
	return dynamicObject == null ? reflectObjectFieldName(object, index) : dynamicObject.nameAt(index);
}
#end

@:hlNative("haxeon_runtime", "__reflect_is_function")
internal extern function reflectIsFunction(value:Dynamic):Bool;

#if !wasm
@:hlNative("haxeon_runtime", "__reflect_copy")
internal extern function reflectCopy(object:Dynamic):Dynamic;
#end

/** Reading and writing the fields of values by name, and comparing values whose types are not known statically. */
class Reflect {
	/** A shallow copy of the anonymous object `object`, with the same fields and values; null for null. */
	public static function copy(object:Dynamic):Dynamic {
		#if wasm
		if (object == null)
			return null;
		var dynamicObject = runtime.DynamicObject.of(object);
		if (dynamicObject == null)
			return reflectObjectCopy(object);
		var result:Dynamic = {};
		for (name in fields(object))
			setField(result, name, field(object, name));
		return result;
		#else
		// The native adapter retains declaration types, including null-valued fields.
		return reflectCopy(object);
		#end
	}

	/**
	 * The value of the field `field` of `object`, or null when it has none. A string's or an array's `length`, and a
	 * string's methods, are fields too.
	 */
	public static inline function field(object:Dynamic, field:String):Dynamic {
		if (field == "$haxeonObservableState") return null;
		if (Std.isOfType(object, String)) {
			var text:String = object;
			return runtime.StringMethods.field(text, field);
		}
		// An array's length is a field of it in Haxe (`json.items.length`), as a String's is.
		if (field == "length" && Std.isOfType(object, Array)) {
			var array:Array<Dynamic> = object;
			return array.length;
		}
		return reflectField(object, field);
	}

	/** Sets the field `field` of `object` to `value`, adding it to an anonymous object that lacks it. */
	public static inline function setField(object:Dynamic, field:String, value:Dynamic):Void {
		if (field == "$haxeonObservableState") return;
		reflectSetField(object, field, value);
	}

	/** Whether `object` has the field `field`. */
	public static inline function hasField(object:Dynamic, field:String):Bool
		return field == "$haxeonObservableState" ? false : reflectHasField(object, field);

	/** Removes a field from a dynamic object; returns false when it was absent. */
	public static inline function deleteField(object:Dynamic, field:String):Bool
		return field == "$haxeonObservableState" ? false : reflectDeleteField(object, field);

	/** The names of the fields of `object`: an anonymous object's, or an instance's own variables. */
	public static function fields(object:Dynamic):Array<String> {
		var result:Array<String> = [];
		for (index in 0...reflectFieldCount(object)) {
			// A field the compiler stores in two slots is listed once: the runtime names one of them null.
			var name:Null<String> = reflectFieldName(object, index);
			if (name != null && name != "$haxeonObservableState") result.push(name);
		}
		return result;
	}

	/** Whether `value` is a function. */
	public static inline function isFunction(value:Dynamic):Bool
		return reflectIsFunction(value);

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
