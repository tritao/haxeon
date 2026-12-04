package runtime;

/*
 * The class of a value at run time (`Type.getClass`, `Type.typeof`). The compiler makes the native per program that loads this
 * module, from the program's classes: a search on the object's stable type hash (docs/design/TYPE_VALUES.md, option 2d).
 */

@:hlNative("haxeon_runtime", "__type_class_of")
internal extern function nativeClassOf(value:Dynamic):Null<TypeDescriptor>;

/**
 * The descriptor of the class `value` is an object of: null for null and for a value of no class (a number, a string, a
 * structure, a function, an enum value, a value class's value).
 */
function classOf(value:Dynamic):Null<TypeDescriptor>
	return value == null ? null : nativeClassOf(value);
