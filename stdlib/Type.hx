/**
 * Haxe's `Type` API, for code written for Haxe: each function reads the class's or enum's descriptor (`Class<T>`,
 * `Enum<T>`). The compiler still provides the functions that need more than a descriptor: `createInstance`,
 * `createEmptyInstance`, `createEnum`, `createEnumIndex`, `allEnums`, `enumIndex`, `enumConstructor`, `enumParameters` and
 * `enumEq`; `getClass`, `getEnum`, `typeof`, `resolveClass` and `resolveEnum` are not supported yet.
 */
class Type {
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
