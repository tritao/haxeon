package haxeon.ui.style;

/**
 * The type of widget style rules select on, such as `Button.WidgetType`. A widget declares its type once, as a static of its own,
 * and its rules and its nodes name that static: a misspelt type is a compile error, not a rule that matches nothing. There
 * is no conversion from `String`.
 */
abstract StyleType(String) to String {
	/** A type named `name`; declare it once, on the widget it is the type of. */
	public inline function new(name:String)
		this = name;

	/** The type's name, as the inspector shows it. */
	public var name(get, never):String;

	inline function get_name():String
		return this;
}
