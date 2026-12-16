package haxeon.ui.style;

/**
 * A class or tag style rules select on, such as `Button.Secondary`. The widget or component that gives a node the class
 * declares it once, as a static of its own, and rules name that static: a misspelt class is a compile error, not a rule that
 * matches nothing. There is no conversion from `String`.
 */
abstract StyleClass(String) to String {
	/** A class named `name`; declare it once, on the widget or component that owns it. */
	public inline function new(name:String)
		this = name;

	/** The class's name, as the inspector shows it. */
	public var name(get, never):String;

	inline function get_name():String
		return this;
}
