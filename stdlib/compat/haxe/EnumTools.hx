package haxe;

/**
 * Haxe's extensions of an enum itself, with `using haxe.EnumTools`: `Color.getName()`, `Color.getConstructors()`,
 * `Color.createAll()`. Each is the `Type` function of the same meaning; those that make values call `runtime.EnumOf`, as `Type`
 * does, so a program loads no more than that module for them.
 */
class EnumTools {
	/** The enum's path, as `Type.getEnumName` gives it. */
	public static inline function getName<T>(e:Enum<T>):String
		return e.name;

	/** The names of the enum's cases, in declaration order, as `Type.getEnumConstructs` gives them. */
	public static inline function getConstructors<T>(e:Enum<T>):Array<String>
		return e.cases();

	/** The case named `constr` made with `params`, as `Type.createEnum` makes it. */
	public static inline function createByName<T>(e:Enum<T>, constr:String, ?params:Array<Dynamic>):T
		return runtime.EnumOf.createEnum(e, constr, params);

	/** The case `index` made with `params`, as `Type.createEnumIndex` makes it. */
	public static inline function createByIndex<T>(e:Enum<T>, index:Int, ?params:Array<Dynamic>):T
		return runtime.EnumOf.createEnumIndex(e, index, params);

	/** The values of the cases without arguments, in declaration order, as `Type.allEnums` gives them. */
	public static inline function createAll<T>(e:Enum<T>):Array<T>
		return runtime.EnumOf.allEnums(e);
}

/**
 * Haxe's extensions of an enum value: `getName()`, `getParameters()`, `getIndex()` and `equals(other)`, the same as
 * `Type.enumConstructor`, `Type.enumParameters`, `Type.enumIndex` and `Type.enumEq`. As in Haxe they apply to every enum
 * value without a `using`, after the extensions of the value's own `@:using` and of its module's `using`. Each is specialized
 * at the value's enum, so on a value of a known enum it reads the case where it is, as the `Type` function does there. They
 * call `runtime.EnumOf`, not `Type`, so a program loads no more than that module for them.
 */
class EnumValueTools {
	/** The name of the case `e` is. */
	public static inline function getName<T:EnumValue>(e:T):String
		return runtime.EnumOf.enumConstructor(e);

	/** The arguments `e` was made with, as a new array. */
	public static inline function getParameters<T:EnumValue>(e:T):Array<Dynamic>
		return runtime.EnumOf.enumParameters(e);

	/** The index of the case `e` is among its enum's cases. */
	public static inline function getIndex<T:EnumValue>(e:T):Int
		return runtime.EnumOf.enumIndex(e);

	/** Whether `a` and `b` are the same case with equal arguments, compared deeply as `Type.enumEq` compares them. */
	public static inline function equals<T:EnumValue>(a:T, b:T):Bool
		return runtime.EnumOf.enumEq(a, b);
}
