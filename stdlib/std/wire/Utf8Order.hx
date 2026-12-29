package std.wire;

/**
 * The order the codecs write string map keys and named enum map keys in. Each format's writer declares a `compareUtf8`
 * over it, which the generated codecs call: a codec loads its own writer, and need load no other format's.
 */
class Utf8Order {
	/** Compares `left` and `right` by their encoded UTF-8 bytes (identical to Unicode scalar value order). */
	public static function compare(left:String, right:String):Int {
		var leftOffset = 0,
			rightOffset = 0,
			leftEnd = std.text.Storage.end(left),
			rightEnd = std.text.Storage.end(right);
		while (leftOffset < leftEnd && rightOffset < rightEnd) {
			var leftCode = std.text.Storage.codePointAt(left, leftOffset),
				rightCode = std.text.Storage.codePointAt(right, rightOffset);
			if (leftCode < rightCode)
				return -1;
			if (leftCode > rightCode)
				return 1;
			leftOffset = std.text.Storage.next(left, leftOffset);
			rightOffset = std.text.Storage.next(right, rightOffset);
		}
		return leftOffset < leftEnd ? 1 : (rightOffset < rightEnd ? -1 : 0);
	}
}
