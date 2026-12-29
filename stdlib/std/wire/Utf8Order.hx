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
			leftEnd = left.byteLength(),
			rightEnd = right.byteLength();
		while (leftOffset < leftEnd && rightOffset < rightEnd) {
			var leftCode = left.utf8Bytes().codePointAt(leftOffset),
				rightCode = right.utf8Bytes().codePointAt(rightOffset);
			if (leftCode < rightCode)
				return -1;
			if (leftCode > rightCode)
				return 1;
			leftOffset = left.utf8Bytes().offsetAfter(leftOffset);
			rightOffset = right.utf8Bytes().offsetAfter(rightOffset);
		}
		return leftOffset < leftEnd ? 1 : (rightOffset < rightEnd ? -1 : 0);
	}
}
