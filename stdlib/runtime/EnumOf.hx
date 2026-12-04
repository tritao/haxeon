package runtime;

/*
 * The enum of a value at run time (`Type.getEnum`, `Type.typeof`). The compiler makes the native per program that loads this
 * module, from the program's enums: a test against each enum in turn (docs/design/TYPE_VALUES.md, `EnumDescriptorOf`).
 */

@:hlNative("haxeon_runtime", "__type_enum_of")
internal extern function nativeEnumOf(value:Dynamic):Null<TypeDescriptor>;

/** The descriptor of the enum `value` is a value of: null for null and for a value of no enum. */
function enumOf(value:Dynamic):Null<TypeDescriptor>
	return value == null ? null : nativeEnumOf(value);
