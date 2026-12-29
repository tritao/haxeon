package std.builtin;

import std.text.StringView;

/**
 * `String.view`, apart from `StringMethods` so that `std.text.StringView` loads only where a source calls a method named
 * `view`.
 **/
class StringViewMethods {
	/**
		`text.view()`: the UTF-8 of `text`, read where it lies (`std.text.StringView`): no byte is copied and no object made. A
		borrowed view, which cannot be stored.
	 **/
	@:noGc public static inline function view(text:String):StringView
		return StringView.ofString(text);
}
