/**
 * Haxe's `Type` API, for code written for Haxe: each function reads the class's or enum's descriptor (`Class<T>`,
 * `Enum<T>`). The compiler writes out `enumIndex`, `enumConstructor`, `enumParameters` and `enumEq` of a value whose enum it
 * knows, and runs the bodies here on any other. It expands every call of the functions that make objects and enum values,
 * declared `extern` without a body: on a class or enum named where they are called to the construction or the case, on one
 * held as a value to a call of `runtime.ClassOf`'s or `runtime.EnumOf`'s function of the same name. A call on a named class or
 * enum so reaches no code that makes the values of every one.
 */
class Type {
	/** The class `o` is an object of, `String` for a string; null for null and for a value of no class. */
	public static function getClass<T>(o:T):Null<Class<T>> {
		var value:Dynamic = o;
		if (value is String)
			return cast String;
		return cast runtime.ClassOf.classOf(value);
	}

	/** The enum `o` is a value of; null for null and for a value of no enum. */
	public static function getEnum(o:Dynamic):Null<Enum<Dynamic>>
		return cast runtime.EnumOf.enumOf(o);

	/**
	 * The index of the case `e` is among its enum's cases. A value whose enum is known where it is written is read in place;
	 * any other is found at run time, and throws when it is no enum value, null included.
	 */
	public static function enumIndex(e:Dynamic):Int
		return runtime.EnumOf.enumIndex(e);

	/** The name of the case `e` is, as `enumIndex` finds it. */
	public static function enumConstructor(e:Dynamic):String
		return runtime.EnumOf.enumConstructor(e);

	/**
	 * The arguments `e` was made with, as a new array, as `enumIndex` finds its case. Each enum whose values reach `Dynamic`
	 * can be read, which is every enum a value of this function can be.
	 */
	public static function enumParameters(e:Dynamic):Array<Dynamic>
		return runtime.EnumOf.enumParameters(e);

	/**
	 * Whether `a` and `b` are the same case with equal arguments, compared deeply: through the enum's own equality where it is
	 * known where the call is written, else through the enum each value holds.
	 */
	public static function enumEq(a:Dynamic, b:Dynamic):Bool
		return runtime.EnumOf.enumEq(a, b);

	/**
	 * The case `index` of the enum `e`, made with `params`. Throws for an index out of range, for a case with arguments given
	 * none, and for a count of arguments the case does not take. A generic enum held as a value is made at `Dynamic` arguments.
	 */
	public static extern function createEnumIndex<T>(e:Enum<T>, index:Int, ?params:Array<Dynamic>):T;

	/** The case of the enum `e` named `constr`, made with `params`, as `createEnumIndex` makes it; throws for an unknown name. */
	public static extern function createEnum<T>(e:Enum<T>, constr:String, ?params:Array<Dynamic>):T;

	/**
	 * An object of the class `cl` made by its constructor with `args`, each converted to its parameter's type as from `Dynamic`.
	 * Throws for a count of arguments the constructor does not take, and for a class that is no class the program can make
	 * objects of (an interface, an abstract or extern class, a value class, a class without a constructor). A generic class held
	 * as a value is made at `Dynamic` arguments. On a class named where it is called, with `args` an array literal, it is the
	 * construction, checked as `new` is.
	 */
	public static extern function createInstance<T>(cl:Class<T>, args:Array<Dynamic>):T;

	/**
	 * An object of the class `cl` made without running its constructor: its variables hold their type's default, null for a
	 * reference. Throws for a class `createInstance` throws for.
	 */
	public static extern function createEmptyInstance<T>(cl:Class<T>):T;

	/**
	 * The class or interface whose path is `name` (`pack.Child`): any of the program's own modules, and a standard library one
	 * declared `@:keep`, as Haxe's `-dce std` keeps them; null for any other name.
	 */
	public static function resolveClass(name:String):Null<Class<Dynamic>>
		return cast runtime.ClassOf.resolve(name);

	/** The enum whose path is `name`, found among the declarations `resolveClass` finds classes among; null for any other. */
	public static function resolveEnum(name:String):Null<Enum<Dynamic>>
		return cast runtime.EnumOf.resolve(name);

	/** The values of the enum `e`'s cases without arguments, in declaration order. */
	public static extern function allEnums<T>(e:Enum<T>):Array<T>;

	/** What kind of value `v` is, with its class or enum when it has one. */
	public static function typeof(v:Dynamic):ValueType {
		if (v == null)
			return TNull;
		if (v is Bool)
			return TBool;
		if (v is Int)
			return TInt;
		if (v is Float)
			return TFloat;
		if (Reflect.isFunction(v))
			return TFunction;
		if (v is String)
			return TClass(cast String);
		var enumDescriptor = runtime.EnumOf.enumOf(v);
		if (enumDescriptor != null)
			return TEnum(cast enumDescriptor);
		var classDescriptor = runtime.ClassOf.classOf(v);
		if (classDescriptor != null)
			return TClass(cast classDescriptor);
		return TObject;
	}

	/** The class's path: `Child`, `haxe.ds.StringMap`. */
	public static inline function getClassName(c:Class<Dynamic>):String
		return c.name;

	/** The enum's path. */
	public static inline function getEnumName(e:Enum<Dynamic>):String
		return e.name;

	/** The class's base class; null for a class without one. */
	public static inline function getSuperClass(c:Class<Dynamic>):Null<Class<Dynamic>>
		return c.superClass;

	/** The class's instance fields: its own methods, then its own variables, then its base's, each in declaration order. */
	public static inline function getInstanceFields(c:Class<Dynamic>):Array<String>
		return c.instanceFields();

	/** The class's own statics, in declaration order. */
	public static inline function getClassFields(c:Class<Dynamic>):Array<String>
		return c.classFields();

	/** The enum's cases, in declaration order. */
	public static inline function getEnumConstructs(e:Enum<Dynamic>):Array<String>
		return e.cases();
}

/** What kind of value a value is (`Type.typeof`). */
enum ValueType {
	/** Null. */
	TNull;

	/** An Int. */
	TInt;

	/** A Float that is not an Int. */
	TFloat;

	/** A Bool. */
	TBool;

	/** A structure, a class or enum value, or any other object of no class. */
	TObject;

	/** A function. */
	TFunction;

	/** An object of class `c`, or a string (`String`). */
	TClass(c:Class<Dynamic>);

	/** A value of enum `e`. */
	TEnum(e:Enum<Dynamic>);

	/** A value of no other kind. */
	TUnknown;
}
