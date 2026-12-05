package std;

/**
 * A class as a value: a class name written where a value goes (`var type = Child;`), Haxe's `Class<T>`. `T` is the class's
 * type, known only to the typer: every `Class<T>` of one declaration is its one runtime descriptor, whatever `T` is. It is
 * a `TypeValue<T>`.
 */
abstract Class<T>(runtime.TypeDescriptor) {
	/** The class's path: `Child`, `haxe.ds.StringMap`. */
	public var name(get, never):String;

	/** The class's base class; null for a class without one. */
	public var superClass(get, never):Null<Class<Dynamic>>;

	inline function get_name():String
		return this.name;

	inline function get_superClass():Null<Class<Dynamic>>
		return cast this.base;

	/** The class's instance fields: its own methods, then its own variables, then its base's, each in declaration order. */
	public inline function instanceFields():Array<String>
		return this.instanceFields();

	/** The class's own statics, in declaration order. */
	public inline function classFields():Array<String>
		return this.classFields();

	/** Whether `value` is an instance of the class or of a class extending it, as `value is T` is. */
	public inline function isInstance(value:Dynamic):Bool
		return runtime.TypeTest.isInstance(value, this);

	/** `value` as a `T` when it is an instance of the class (`isInstance`), else null. */
	public inline function downcast(value:Dynamic):Null<T>
		return isInstance(value) ? cast value : null;

	/** Whether `value` is an instance of the class itself, not of a class extending it, as `Std.isExactType` is. */
	public inline function isExactInstance(value:Dynamic):Bool
		return runtime.TypeTest.isExactInstance(value, this);

	/** The class's path. */
	public inline function toString():String
		return this.name;
}
