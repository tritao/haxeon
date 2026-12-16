package std.bytes;

/**
 * `bytes.toHex()`: the bytes as lowercase hexadecimal. Written in Haxe once for every target; the
 * compiler maps the method to this function (`PlatformAbi`) and loads this module only where a program calls it, so the
 * Bytes module every program loads stays free of what this one uses.
 */
function toHex(bytes:Bytes):String {
	var len = bytes.length;
	if (len == 0) return "";
	var out = Bytes.alloc(len << 1);
	for (index in 0...len) {
		var value = bytes.get(index);
		var dst = index << 1;
		out.set(dst, hexDigit(value >> 4));
		out.set(dst + 1, hexDigit(value & 15));
	}
	return out.toString();
}

/** The lowercase hexadecimal digit of the four-bit `value`. */
internal inline function hexDigit(value:Int):Int
	return value < 10 ? "0".code + value : "a".code + value - 10;
