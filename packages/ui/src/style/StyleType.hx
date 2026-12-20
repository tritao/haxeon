package haxeon.ui.style;

/**
 * The type of widget style rules select on, such as `Button.Kind`. A widget declares its type once, as a static of its own,
 * and its rules and its nodes name that static: a misspelt type is a compile error, not a rule that matches nothing. There
 * is no conversion from `String`.
 */
abstract StyleType(String) to String {
	/**
	 * The type a span of text resolves as (`Text.SpanKind`), under its paragraph's style. Only rules of this type may
	 * set a span's lines and mark (`StyleProperty.spanOnly`).
	 */
	public static final TextSpan = StyleType("span");

	/** A type named `name`; declare it once, on the widget it is the type of. */
	public inline function new(name:String)
		this = name;

	/** The type's name, as the inspector shows it. */
	public var name:String {
		inline get return this;
	}

}
