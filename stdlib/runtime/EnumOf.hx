package runtime;

/*
 * The enum of a value at run time (`Type.getEnum`, `Type.typeof`), its case (`Type.enumIndex`) and its arguments
 * (`Type.enumParameters`). The compiler makes the natives per program that loads this module, from the program's enums: a
 * test against each enum in turn (docs/design/TYPE_VALUES.md, `EnumDescriptorOf`), and for the arguments a call of the
 * helper that reads them, which each enum with arguments has once its values reach `Dynamic`.
 */

@:hlNative("haxeon_runtime", "__type_enum_of")
internal extern function nativeEnumOf(value:Dynamic):Null<TypeDescriptor>;

/** The descriptor of the enum `value` is a value of: null for null and for a value of no enum. */
function enumOf(value:Dynamic):Null<TypeDescriptor>
	return value == null ? null : nativeEnumOf(value);

@:hlNative("haxeon_runtime", "__type_enum_index")
internal extern function nativeEnumIndex(value:Dynamic):Int;

/** The index of the case `value` is among its enum's cases; throws for a value of no enum, null included. */
function enumIndex(value:Dynamic):Int
	return nativeEnumIndex(value);

/** The arguments of the enum value `value`, as a new array; null for a value of an enum with no argument in any case. */
@:hlNative("haxeon_runtime", "__type_enum_parameters")
internal extern function nativeEnumParameters(value:Dynamic):Null<Array<Dynamic>>;

/** The arguments `value` was made with, as a new array; throws for a value of no enum, null included. */
function enumParameters(value:Dynamic):Array<Dynamic>
	return nativeEnumParameters(value) ?? [];
