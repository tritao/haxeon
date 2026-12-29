package compiler.types.typing;

/**
	A text cut by a count of its bytes: a fixed-width hex digest, a known run of segments, or the name after an owner's.
	Either end of the text answers for a count outside it; a count within it is between two code points.
 **/
class TextPrefix {
	/** The first `bytes` bytes of `text`. */
	public static function of(text:String, bytes:Int):String {
		var view = text.utf8Bytes();
		return bytes >= view.length ? text : text.slice(text.startIndex(), view.textIndex(bytes));
	}

	/** `text` after its first `bytes` bytes. */
	public static function after(text:String, bytes:Int):String {
		var view = text.utf8Bytes();
		return bytes >= view.length ? "" : text.slice(view.textIndex(bytes));
	}
}
