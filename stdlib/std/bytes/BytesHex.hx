package std.bytes;

/**
 * `bytes.toHex()`: the bytes as lowercase hexadecimal. Written in Haxe once for every target; the
 * compiler maps the method to this function (`PlatformAbi`) and loads this module only where a program calls it, so the
 * Bytes module every program loads stays free of what this one uses.
 */
function toHex(bytes:Bytes):String {
	var text = new std.text.StringBuilder();
	for (index in 0...bytes.length) {
		var value = bytes.get(index);
		text.appendChar(hexDigit(value >> 4));
		text.appendChar(hexDigit(value & 15));
	}
	return text.toString();
}

/** The lowercase hexadecimal digit of the four-bit `value`. */
internal inline function hexDigit(value:Int):Int
	return value < 10 ? "0".code + value : "a".code + value - 10;
