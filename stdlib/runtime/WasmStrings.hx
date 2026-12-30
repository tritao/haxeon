package runtime;

#if wasm
import runtime.RuntimeData;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function utf8Length(text:String):Int;

@:hlNative("haxeon_runtime", "__string_byte_at")
internal extern function byteAt(text:String, offset:Int):Int;

@:hlNative("haxeon_runtime", "__string_byte_slice")
internal extern function byteSlice(text:String, start:Int, end:Int):String;

/** Shared Wasm implementations of String algorithms (`compare`, `split` and integer formatting), over its UTF-8 bytes. */
@:pure
class WasmStrings {
	/** Lexicographic UTF-8 / code-point comparison of two strings; null sorts before non-null. */
	public static function compare(left:Null<String>, right:Null<String>):Int {
		if (left == null)
			return right == null ? 0 : -1;
		if (right == null)
			return 1;
		var leftLen = utf8Length(left), rightLen = utf8Length(right);
		var limit = leftLen < rightLen ? leftLen : rightLen;
		for (index in 0...limit) {
			var a = byteAt(left, index), b = byteAt(right, index);
			if (a != b)
				return a < b ? -1 : 1;
		}
		return leftLen < rightLen ? -1 : leftLen > rightLen ? 1 : 0;
	}

	/** `text.split(delimiter)`: parts between occurrences of `delimiter`, or code points when `delimiter` is empty. */
	public static function split(text:String, delimiter:String):Array<String> {
		var result:Array<String> = [];
		var sourceLen = utf8Length(text), sepLen = utf8Length(delimiter);
		if (sepLen == 0) {
			var scan = 0;
			while (scan < sourceLen) {
				var lead = byteAt(text, scan);
				var step = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1;
				var next = scan + step;
				if (next > sourceLen)
					next = sourceLen;
				result.push(byteSlice(text, scan, next));
				scan = next;
			}
			return result;
		}
		var scan = 0, start = 0;
		while (scan + sepLen <= sourceLen) {
			var matched = true;
			for (i in 0...sepLen)
				if (byteAt(text, scan + i) != byteAt(delimiter, i)) {
					matched = false;
					break;
				}
			if (matched) {
				result.push(byteSlice(text, start, scan));
				scan += sepLen;
				start = scan;
			} else {
				scan++;
			}
		}
		result.push(byteSlice(text, start, sourceLen));
		return result;
	}

	/** Formats a signed 32-bit integer in decimal, including `-2147483648`. */
	public static function intToString(value:Int):String
		return int64ToString((value:Int64));

	/** Formats a signed 64-bit integer in decimal, including `-9223372036854775808`. */
	public static function int64ToString(value:Int64):String
		return formatUInt64(value < 0 ? -value : value, value < 0);

	/** Formats a 64-bit integer's bits as an unsigned decimal integer. */
	public static function uint64ToString(value:Int64):String
		return formatUInt64(value, false);

	static function formatUInt64(magnitude:Int64, negative:Bool):String {
		var high:Int64 = magnitude;
		var hasTail = magnitude < 0;
		var tail = 0;
		if (hasTail) {
			high = (magnitude >>> 1) / 5;
			tail = (magnitude - high * 10).toInt();
		}
		var n = high, digits = hasTail ? 2 : 1;
		while (n >= 10) {
			n = n / 10;
			digits++;
		}
		var length = digits + (negative ? 1 : 0);
		var out = RuntimeData.asciiString(length);
		if (negative)
			RuntimeData.setAscii(out, 0, "-".code);
		var pos = length - 1;
		if (hasTail) {
			RuntimeData.setAscii(out, pos, "0".code + tail);
			pos--;
		}
		n = high;
		while (true) {
			var q = n / 10;
			RuntimeData.setAscii(out, pos, "0".code + (n - q * 10).toInt());
			if (q == 0)
				break;
			n = q;
			pos--;
		}
		return out;
	}
}
#end
