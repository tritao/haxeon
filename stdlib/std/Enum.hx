package std;

/**
 * An enum as a value: an enum name written where a value goes, Haxe's `Enum<T>`. `T` is the enum's type, known only to the
 * typer: every `Enum<T>` of one declaration is its one runtime descriptor. It is a `TypeValue<T>`.
 */
abstract Enum<T>(runtime.TypeDescriptor) {
	/** The enum's path. */
	public var name(get, never):String;

	inline function get_name():String
		return this.name;

	/** The enum's cases, in declaration order. */
	public inline function cases():Array<String>
		return this.cases();

	/** Whether `value` is a value of the enum, as `value is T` is. */
	public inline function isInstance(value:Dynamic):Bool
		return runtime.TypeTest.isInstance(value, this);

	/** The enum's path. */
	public inline function toString():String
		return this.name;
}
