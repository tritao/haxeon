package runtime;

/*
 * The enum of a value at run time (`Type.getEnum`, `Type.typeof`), its case (`Type.enumIndex`) and its arguments
 * (`Type.enumParameters`), an enum found by its path (`Type.resolveEnum`), and the values of an enum held as a value (`Type.createEnumIndex`, `Type.allEnums`). The compiler
 * makes the natives per program that calls them, from the program's enums: a test against each enum in turn
 * (docs/design/TYPE_VALUES.md, `EnumDescriptorOf`), and for the arguments a call of the helper that reads them, which each
 * enum with arguments has once its values reach `Dynamic`; to find an enum by its path (`Type.resolveEnum`), a search among the
 * program's own enums and the `@:keep` ones; to make a value, a test against each enum descriptor the program has, and a call of
 * that enum's creator.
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

/** The name of the case `value` is; throws for a value of no enum, null included. */
function enumConstructor(value:Dynamic):String {
	var descriptor = enumOf(value);
	if (descriptor == null)
		throw new std.RuntimeError(InvalidCast, "Not an enum value");
	return descriptor.cases()[enumIndex(value)];
}

/**
 * Whether `a` and `b` are the same case with equal arguments, compared deeply. The typer writes every call of it out, through
 * the enum's reflective equality where it knows the enum and through the enum each value holds where it does not, so this body
 * is that call too.
 */
function enumEq(a:Dynamic, b:Dynamic):Bool
	return runtime.EnumOf.enumEq(a, b);

@:hlNative("haxeon_runtime", "__type_resolve_enum")
internal extern function nativeResolve(name:String):Null<TypeDescriptor>;

/**
 * The descriptor of the enum whose path is `name`: any of the program's own modules, and a standard library one declared
 * `@:keep`, as Haxe's `-dce std` keeps them; null for any other name.
 */
function resolve(name:String):Null<TypeDescriptor>
	return nativeResolve(name);

@:hlNative("haxeon_runtime", "__type_enum_create")
internal extern function nativeCreate(type:TypeDescriptor, index:Int, arguments:Null<Array<Dynamic>>):Dynamic;

/**
 * The case `index` of the enum `type` made with `arguments`; null for a case with arguments when `arguments` is null or empty.
 * Throws for an index out of range, for a count of arguments the case does not take, and for a `type` that is no enum. Not
 * generic, so the program's assembly sees the native called: a generic function's specializations are made after it.
 */
internal function create(type:TypeDescriptor, index:Int, arguments:Null<Array<Dynamic>>):Dynamic
	return nativeCreate(type, index, arguments);

/*
 * `Type.createEnumIndex`, `Type.createEnum` and `Type.allEnums` on an enum held as a value, which `haxe.EnumTools` calls too, so
 * the tools load no more than this module. The typer writes a call of them out on an enum named where it is written
 * (`EnumCreation`), and a call of `Type`'s, which have no body, as a call of these on any other; these bodies run on an enum
 * held as a value, through the enum's creator, which the program makes once typed code calls the native.
 */

/**
 * The case `index` of the enum `e`, made with `params`. Throws for an index out of range, for a case with arguments given
 * none, and for a count of arguments the case does not take. A generic enum held as a value is made at `Dynamic` arguments.
 */
@:noWarning("throw-non-exception")
function createEnumIndex<T>(e:Enum<T>, index:Int, ?params:Array<Dynamic>):T {
	var value = create(cast e, index, params);
	if (value == null)
		throw new Exception('Constructor ${e.name}.${e.cases()[index]} takes parameters');
	return cast value;
}

/** The case of the enum `e` named `constr`, made with `params`, as `createEnumIndex` makes it; throws for an unknown name. */
@:noWarning("throw-non-exception")
function createEnum<T>(e:Enum<T>, constr:String, ?params:Array<Dynamic>):T {
	var index = e.cases().indexOf(constr);
	if (index < 0)
		throw new Exception('Unknown enum constructor ${e.name}.$constr');
	return createEnumIndex(e, index, params);
}

/** The values of the enum `e`'s cases without arguments, in declaration order. */
function allEnums<T>(e:Enum<T>):Array<T> {
	var all:Array<T> = [];
	for (index in 0...e.cases().length) {
		var value = create(cast e, index, null);
		if (value != null)
			all.push(cast value);
	}
	return all;
}
