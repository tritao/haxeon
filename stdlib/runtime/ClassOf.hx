package runtime;

/*
 * The class of a value at run time (`Type.getClass`, `Type.typeof`), a class or interface found by its path
 * (`Type.resolveClass`), and the objects of a class held as a value (`Type.createInstance`, `Type.createEmptyInstance`). The
 * compiler makes each native per program that calls it, from the program's classes: a search on the object's stable type hash
 * (docs/design/TYPE_VALUES.md, option 2d); a search on the path among the program's own declarations and the `@:keep` ones
 * (decision 4); and a test against each class descriptor the program has, with a call of that class's creator.
 */

@:hlNative("haxeon_runtime", "__type_class_of")
internal extern function nativeClassOf(value:Dynamic):Null<TypeDescriptor>;

/**
 * The descriptor of the class `value` is an object of: null for null and for a value of no class (a number, a string, a
 * structure, a function, an enum value, a value class's value).
 */
function classOf(value:Dynamic):Null<TypeDescriptor>
	return value == null ? null : nativeClassOf(value);

@:hlNative("haxeon_runtime", "__type_resolve_class")
internal extern function nativeResolve(name:String):Null<TypeDescriptor>;

/**
 * The descriptor of the class or interface whose path is `name` (`pack.Child`): any of the program's own modules, and a
 * standard library one declared `@:keep`, as Haxe's `-dce std` keeps them; null for any other name.
 */
function resolve(name:String):Null<TypeDescriptor>
	return nativeResolve(name);

@:hlNative("haxeon_runtime", "__type_class_create")
internal extern function nativeCreate(type:TypeDescriptor, arguments:Array<Dynamic>):Dynamic;

@:hlNative("haxeon_runtime", "__type_class_create_empty")
internal extern function nativeCreateEmpty(type:TypeDescriptor):Dynamic;

/*
 * `Type.createInstance` and `Type.createEmptyInstance` on a class held as a value: the compiler expands every call of them, to
 * the construction on a class named where it is written and to a call of these on any other (`TypeReflection`), so only a
 * program that makes an object of a held class reaches these bodies, and only one that reaches them has the class creators.
 */

/**
 * An object of the class `cl` made by its constructor with `args`, each converted to its parameter's type as from `Dynamic`.
 * Throws for a count of arguments the constructor does not take, and for a class that is no class the program can make
 * objects of (an interface, an abstract or extern class, a value class, a class without a constructor). A generic class is
 * made at `Dynamic` arguments.
 */
function createInstance<T>(cl:Class<T>, args:Array<Dynamic>):T
	return cast create(cast cl, args);

/**
 * An object of the class `cl` made without running its constructor: its variables hold their type's default, null for a
 * reference. Throws for a class `createInstance` throws for.
 */
function createEmptyInstance<T>(cl:Class<T>):T
	return cast createEmpty(cast cl);

/**
 * `createInstance` on the descriptor. Not generic, so the program's assembly sees the native called: a generic function's
 * specializations are made after it.
 */
internal function create(type:TypeDescriptor, arguments:Array<Dynamic>):Dynamic
	return nativeCreate(type, arguments);

/** `createEmptyInstance` on the descriptor, not generic as `create` is not. */
internal function createEmpty(type:TypeDescriptor):Dynamic
	return nativeCreateEmpty(type);
