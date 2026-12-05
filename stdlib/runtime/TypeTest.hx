package runtime;

/*
 * A type test against a type held as a value (`Std.isOfType(value, type)` with `type` a variable). The compiler makes the
 * native per program that loads this module, from the declarations the program has as values: a search on the descriptor's
 * hash, where each declaration's arm is the test `value is T` compiles to (docs/design/TYPE_VALUES.md).
 */

@:hlNative("haxeon_runtime", "__type_is_instance")
internal extern function nativeIsInstance(value:Dynamic, type:TypeDescriptor, hash:Int, exact:Bool):Bool;

/** Whether `value` is of the class, interface or enum `type` describes, as `value is T` is; false for no type. */
function isInstance(value:Dynamic, type:Null<TypeDescriptor>):Bool
	return type != null && nativeIsInstance(value, type, type.hash, false);

/** Whether `value` is an object of the class `type` describes and not of a subclass, as `Std.isExactType` is. */
function isExactInstance(value:Dynamic, type:Null<TypeDescriptor>):Bool
	return type != null && nativeIsInstance(value, type, type.hash, true);
