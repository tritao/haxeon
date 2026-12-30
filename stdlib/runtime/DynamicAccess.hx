package runtime;

/*
 * Fields of a Dynamic value, by name: the typer calls these for a field read, a field write and a method call on a Dynamic
 * value, and for the copy of a Dynamic value into an anonymous structure. `Reflect` forwards to them.
 *
 * HashLink looks a field up at run time. Wasm has none: a Dynamic object literal is a `runtime.DynamicObject`, and the
 * compiler generates the `__reflect_object_*` natives from the layouts of compiled classes and anonymous records.
 */

#if !wasm
@:hlNative("haxeon_runtime", "__reflect_field")
internal extern function nativeField(object:Dynamic, name:String):Dynamic;

internal inline function nativeSetField(object:Dynamic, name:String, value:Dynamic):Void
	__reflect_set_field(object, name, value);

@:hlNative("haxeon_runtime", "__reflect_has_field")
internal extern function nativeHasField(object:Dynamic, name:String):Bool;

@:hlNative("haxeon_runtime", "__reflect_delete_field")
internal extern function nativeDeleteField(object:Dynamic, name:String):Bool;

@:hlNative("haxeon_runtime", "__reflect_field_count")
internal extern function nativeFieldCount(object:Dynamic):Int;

@:hlNative("haxeon_runtime", "__reflect_field_name")
internal extern function nativeFieldName(object:Dynamic, index:Int):String;

@:hlNative("haxeon_runtime", "__reflect_copy")
internal extern function nativeCopy(object:Dynamic):Dynamic;
#else
@:hlNative("haxeon_runtime", "__reflect_object_copy")
internal extern function objectCopy(object:Dynamic):Dynamic;

@:hlNative("haxeon_runtime", "__reflect_object_field")
internal extern function objectField(object:Dynamic, name:String):Dynamic;

@:hlNative("haxeon_runtime", "__reflect_object_set_field")
internal extern function objectSetField(object:Dynamic, name:String, value:Dynamic):Bool;

@:hlNative("haxeon_runtime", "__reflect_object_delete_field")
internal extern function objectDeleteField(object:Dynamic, name:String):Bool;

@:hlNative("haxeon_runtime", "__reflect_object_field_count")
internal extern function objectFieldCount(object:Dynamic):Int;

@:hlNative("haxeon_runtime", "__reflect_object_field_name")
internal extern function objectFieldName(object:Dynamic, index:Int):String;

internal function nativeField(object:Dynamic, name:String):Dynamic {
	var dynamicObject = DynamicObject.of(object);
	return dynamicObject == null ? objectField(object, name) : dynamicObject.get(name);
}

internal function nativeSetField(object:Dynamic, name:String, value:Dynamic):Void {
	// As HashLink's field store: a null object is a null access, not an object without the field.
	if (object == null)
		throw new std.RuntimeError(NullAccess, "Null access");
	var dynamicObject = DynamicObject.of(object);
	if (dynamicObject != null)
		dynamicObject.set(name, value);
	else if (!objectSetField(object, name, value))
		throw new std.RuntimeError(InvalidState, 'Cannot add field "$name" to a typed object on Wasm');
}

internal function nativeHasField(object:Dynamic, name:String):Bool {
	var dynamicObject = DynamicObject.of(object);
	if (dynamicObject != null)
		return dynamicObject.has(name);
	for (index in 0...objectFieldCount(object))
		if (objectFieldName(object, index) == name)
			return true;
	return false;
}

internal function nativeDeleteField(object:Dynamic, name:String):Bool {
	var dynamicObject = DynamicObject.of(object);
	return dynamicObject == null ? objectDeleteField(object, name) : dynamicObject.remove(name);
}

internal function nativeFieldCount(object:Dynamic):Int {
	var dynamicObject = DynamicObject.of(object);
	return dynamicObject == null ? objectFieldCount(object) : dynamicObject.count();
}

internal function nativeFieldName(object:Dynamic, index:Int):String {
	var dynamicObject = DynamicObject.of(object);
	return dynamicObject == null ? objectFieldName(object, index) : (dynamicObject.nameAt(index) ?? "");
}

internal function nativeCopy(object:Dynamic):Dynamic {
	if (object == null)
		return null;
	var dynamicObject = DynamicObject.of(object);
	if (dynamicObject == null)
		return objectCopy(object);
	var result:Dynamic = {};
	for (name in fields(object))
		setField(result, name, field(object, name));
	return result;
}
#end

#if !wasm
@:hlNative("haxeon_runtime", "__json_value_kind")
internal extern function nativeValueKind(value:Dynamic):Int;

@:hlNative("haxeon_runtime", "__reflect_array_get")
internal extern function nativeArrayGet(value:Dynamic, index:Int):Dynamic;

@:hlNative("haxeon_runtime", "__reflect_array_length")
internal extern function nativeArrayLength(value:Dynamic):Int;
#else
internal function nativeValueKind(value:Dynamic):Int {
	if (value == null)
		return 0;
	if (value is String)
		return 1;
	if (value is Bool)
		return 2;
	if (value is Int)
		return 3;
	if (value is Float)
		return 4;
	if (value is Array)
		return 5;
	return 7;
}

internal function nativeArrayGet(value:Dynamic, index:Int):Dynamic
	return (cast(value, Array<Dynamic>))[index];

internal function nativeArrayLength(value:Dynamic):Int
	return (cast(value, Array<Dynamic>)).length;
#end

@:hlNative("haxeon_runtime", "__reflect_is_function")
internal extern function nativeIsFunction(value:Dynamic):Bool;

/**
 * What `value` is: 0 null, 1 a `String`, 2 a `Bool`, 3 an `Int`, 4 a `Float`, 5 an array, 6 a function, 7 anything else.
 * Wasm does not tell a function apart and answers 7.
 */
inline function valueKind(value:Dynamic):Int
	return nativeValueKind(value);

/** The element at `index` of the array `value`, of any element type. */
inline function arrayGet(value:Dynamic, index:Int):Dynamic
	return nativeArrayGet(value, index);

/** The length of the array `value`, of any element type. */
inline function arrayLength(value:Dynamic):Int
	return nativeArrayLength(value);

/** `object.name`: an array's `length` and a string's methods too, as they are fields of them in Haxe. */
inline function field(object:Dynamic, name:String):Dynamic {
	if (name == Hidden.OBSERVABLE_STATE)
		return null;
	if (hasStringField(name) && object is String) {
		var text:String = object;
		return stringField(text, name);
	}
	if (name == "length" && object is Array) {
		var array:Array<Dynamic> = cast object;
		return array.length;
	}
	return nativeField(object, name);
}

/** `object.name = value`. */
inline function setField(object:Dynamic, name:String, value:Dynamic):Void {
	if (name != Hidden.OBSERVABLE_STATE)
		nativeSetField(object, name, value);
}

/** Whether `object` has a field `name`. */
inline function hasField(object:Dynamic, name:String):Bool
	return name != Hidden.OBSERVABLE_STATE && nativeHasField(object, name);

/** Removes the field `name` from `object`, telling whether it had one. */
inline function deleteField(object:Dynamic, name:String):Bool
	return name != Hidden.OBSERVABLE_STATE && nativeDeleteField(object, name);

/** The names of `object`'s fields. */
function fields(object:Dynamic):Array<String> {
	var result:Array<String> = [];
	for (index in 0...nativeFieldCount(object)) {
		// A field the compiler stores in two slots is listed once: the runtime names one of them null.
		var name:Null<String> = nativeFieldName(object, index);
		if (name != null && !Hidden.is(name))
			result.push(name);
	}
	return result;
}

/**
 * A shallow copy of `object`, with the same fields; the native copy keeps the declared field types, null fields included. A
 * record's copy is a record of the same type, so the copy is of `object`'s type (ADR 0039: the runtime's conversions are
 * the compiler's).
 */
inline function copy<T>(object:Null<T>):Null<T>
	return cast nativeCopy(object);

/**
 * Whether `value` is an object: an anonymous object, a class instance, an array, an enum value or a class; not a string, a
 * number, a `Bool` or a function.
 */
inline function isObject(value:Dynamic):Bool
	return __reflect_is_object(value);

/** Whether `value` is a function. */
inline function isFunction(value:Dynamic):Bool
	return nativeIsFunction(value);

private class Hidden {
	/** The field the reactive runtime keeps on an observable object, which no program sees. */
	public static inline final OBSERVABLE_STATE = "$haxeonObservableState";

	/** What the fields that hold the element types of an instance's `Array<T>` fields start with (`ProgramFacts.elementsField`). */
	static inline final ELEMENTS_PREFIX = "$haxeonElements:";

	/** Whether a field an object lists is the compiler's or the runtime's own. */
	public static inline function is(name:String):Bool
		return name == OBSERVABLE_STATE || name.startsWith(ELEMENTS_PREFIX);
}

// Bound method values for the compiler-owned String representation.

/** A bound varargs closure preserves omitted optional parameters; Wasm lowers the same std intrinsic. */
@:hlNative("std", "make_var_args")
internal extern function makeStringMethod(callback:Array<Dynamic>->Dynamic):Dynamic;

/** Whether `name` is one of the methods a `String` bound dynamically has. */
internal inline function hasStringField(name:String):Bool
	return name == "split" || name == "toLowerCase" || name == "toUpperCase" || name == "toString";

/** The method `name` of the string `value`, read dynamically and bound to it; null for another name. */
internal function stringField(value:String, name:String):Dynamic {
	switch name {
		case "split", "toLowerCase", "toUpperCase", "toString":
			return makeStringMethod(arguments -> invokeStringMethod(value, name, arguments));
		default:
			return null;
	}
}

/** Calls the String method `name` with the arguments a bound method value was given. */
internal function invokeStringMethod(value:String, name:String, arguments:Array<Dynamic>):Dynamic {
	switch name {
		case "split":
			if (arguments.length < 1)
				throw new std.RuntimeError(InvalidState, 'Missing argument to String.$name');
			var separator:String = cast arguments[0];
			return value.split(separator);
		case "toLowerCase":
			return value.toLowerCase();
		case "toUpperCase":
			return value.toUpperCase();
		default:
			return value;
	}
}
