package std;

/**
 * A type as a value: any type a value can be tested against at run time (docs/design/TYPE_VALUES.md). `Int`, `Float`, `Bool`,
 * `Int64`, `Bytes` and `Array` written where a value goes are `TypeValue`s, and a `Class<T>` or `Enum<T>` converts to one.
 * `T` is the type, known only to the typer: every `TypeValue<T>` of one type is its one runtime descriptor. So type values are
 * `Equatable` and `Hashable`, and can be the keys of a `Map` or `HashMap`: two are equal when they are one declaration, whatever
 * its type arguments.
 */
abstract TypeValue<T>(runtime.TypeDescriptor) {
	/** The type's path: `Int`, `Child`, `haxe.ds.StringMap`. */
	public var name:String {
		inline get return this.name;
	}

	/** Whether `value` is a `T` at run time, as `value is T` is: a number that widens to `T` without loss is one. */
	public inline function isInstance(value:Dynamic):Bool
		return runtime.TypeTest.isInstance(value, this);

	/** `value` as a `T` when it is one (`isInstance`), else null. */
	public inline function downcast(value:Dynamic):Null<T>
		return isInstance(value) ? cast value : null;

	/** The type's path. */
	public inline function toString():String
		return this.name;
}
