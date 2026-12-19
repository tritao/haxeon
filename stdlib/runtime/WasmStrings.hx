package runtime;

#if wasm
import runtime.RuntimeData;
import std.bytes.Bytes;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function utf8Length(text:String):Int;

@:hlNative("haxeon_runtime", "__string_byte_at")
internal extern function byteAt(text:String, offset:Int):Int;

@:hlNative("haxeon_runtime", "__string_byte_slice")
internal extern function byteSlice(text:String, start:Int, end:Int):String;

/**
 * Shared Wasm implementations of String algorithms (`split`, `charAt`, `substring`, `indexOf`, `lastIndexOf`, `compare`)
 * built on top of the minimal string representation primitives (`__string_length`, `__string_char_code_at`,
 * `__string_utf8_length`, `__string_byte_at`, `__string_byte_slice`).
 */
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

	/** `text.charAt(index)`: single UTF-16 code unit as a String, or empty when out of bounds. */
	public static function charAt(text:String, index:Int):String {
		if (index < 0 || index >= text.length)
			return "";
		return substring(text, index, index + 1);
	}

	/** `text.substring(start)` with no end index. */
	public static function substringToEnd(text:String, start:Int):String
		return substring(text, start, text.length);

	/** `text.substring(start, end)` in UTF-16 code units, encoding split surrogate halves as WTF-8. */
	public static function substring(text:String, start:Int, end:Int):String {
		var size = text.length;
		if (start < 0)
			start = 0;
		if (start > size)
			start = size;
		if (end < 0)
			end = 0;
		if (end > size)
			end = size;
		if (end < start) {
			var tmp = start;
			start = end;
			end = tmp;
		}
		if (start == end)
			return "";
		var byteLen = utf8Length(text);
		if (byteLen == size)
			return byteSlice(text, start, end);
		var startPos = findUnitOffset(text, byteLen, start);
		var endPos = findUnitOffset(text, byteLen, end);
		var first = startPos >>> 1, firstHalf = (startPos & 1) != 0;
		var last = endPos >>> 1, lastHalf = (endPos & 1) != 0;
		if (!firstHalf && !lastHalf)
			return byteSlice(text, first, last);
		if (firstHalf)
			first += 4;
		var copied = last - first;
		var prefix = firstHalf ? 3 : 0;
		var suffix = lastHalf ? 3 : 0;
		var out = Bytes.alloc(prefix + copied + suffix);
		if (firstHalf)
			writeSurrogate(out, 0, text.charCodeAt(start));
		for (i in 0...copied)
			out.set(prefix + i, byteAt(text, first + i));
		if (lastHalf)
			writeSurrogate(out, prefix + copied, text.charCodeAt(end - 1));
		return out.toString();
	}

	/** `value.indexOf(needle, start)` in UTF-16 code units. */
	public static function indexOf(value:Null<String>, needle:Null<String>, start:Int):Int
		return search(value, needle, start, false);

	/** `value.lastIndexOf(needle, start)` in UTF-16 code units. */
	public static function lastIndexOf(value:Null<String>, needle:Null<String>, start:Int):Int
		return search(value, needle, start, true);

	static function search(value:Null<String>, needle:Null<String>, start:Int, reverse:Bool):Int {
		if (value == null || needle == null)
			return -1;
		var size = value.length, needleSize = needle.length;
		if (start < 0) {
			if (reverse)
				return -1;
			start = 0;
		}
		if (start > size) {
			if (reverse)
				start = size;
			else
				return -1;
		}
		if (needleSize == 0)
			return start;
		var limit = size - needleSize;
		if (reverse) {
			if (start < limit)
				limit = start;
			if (limit < 0)
				return -1;
		} else if (start > limit) {
			return -1;
		}
		var valueByteLen = utf8Length(value), needleByteLen = utf8Length(needle);
		if (valueByteLen == size && needleByteLen == needleSize) {
			if (reverse) {
				var candidate = limit;
				while (candidate >= 0) {
					var matched = true;
					for (i in 0...needleSize)
						if (byteAt(value, candidate + i) != byteAt(needle, i)) {
							matched = false;
							break;
						}
					if (matched)
						return candidate;
					candidate--;
				}
				return -1;
			}
			for (candidate in start...limit + 1) {
				var matched = true;
				for (i in 0...needleSize)
					if (byteAt(value, candidate + i) != byteAt(needle, i)) {
						matched = false;
						break;
					}
				if (matched)
					return candidate;
			}
			return -1;
		}
		var candidate = reverse ? 0 : start;
		var pos = findUnitOffset(value, valueByteLen, candidate);
		var found = -1;
		while (candidate <= limit) {
			var leftPos = pos, rightPos = 0, inner = 0;
			while (inner < needleSize) {
				var leftUnit = unitAt(value, leftPos >>> 1, leftPos & 1);
				var rightUnit = unitAt(needle, rightPos >>> 1, rightPos & 1);
				if (leftUnit != rightUnit)
					break;
				leftPos = nextUnitPos(value, leftPos >>> 1, leftPos & 1);
				rightPos = nextUnitPos(needle, rightPos >>> 1, rightPos & 1);
				inner++;
			}
			if (inner == needleSize) {
				found = candidate;
				if (!reverse)
					return found;
			}
			pos = nextUnitPos(value, pos >>> 1, pos & 1);
			candidate++;
		}
		return found;
	}

	static function findUnitOffset(text:String, byteLen:Int, targetUnit:Int):Int {
		var offset = 0, units = 0;
		while (units < targetUnit && offset < byteLen) {
			var lead = byteAt(text, offset);
			if (lead < 0x80) {
				offset += 1;
				units += 1;
			} else if (lead < 0xE0) {
				offset += 2;
				units += 1;
			} else if (lead < 0xF0) {
				offset += 3;
				units += 1;
			} else {
				if (units + 1 == targetUnit)
					return (offset << 1) | 1;
				offset += 4;
				units += 2;
			}
		}
		return offset << 1;
	}

	static function unitAt(text:String, offset:Int, half:Int):Int {
		var b0 = byteAt(text, offset);
		if (b0 < 0x80)
			return b0;
		if (b0 < 0xE0)
			return ((b0 & 0x1F) << 6) | (byteAt(text, offset + 1) & 0x3F);
		if (b0 < 0xF0)
			return ((b0 & 0x0F) << 12) | ((byteAt(text, offset + 1) & 0x3F) << 6) | (byteAt(text, offset + 2) & 0x3F);
		var scalar = ((b0 & 0x07) << 18) | ((byteAt(text, offset + 1) & 0x3F) << 12)
			| ((byteAt(text, offset + 2) & 0x3F) << 6) | (byteAt(text, offset + 3) & 0x3F);
		var adjusted = scalar - 0x10000;
		return half != 0 ? (0xDC00 | (adjusted & 0x3FF)) : (0xD800 | (adjusted >>> 10));
	}

	static function nextUnitPos(text:String, offset:Int, half:Int):Int {
		var b0 = byteAt(text, offset);
		if (b0 < 0x80)
			return (offset + 1) << 1;
		if (b0 < 0xE0)
			return (offset + 2) << 1;
		if (b0 < 0xF0)
			return (offset + 3) << 1;
		return half == 0 ? ((offset << 1) | 1) : ((offset + 4) << 1);
	}

	static function writeSurrogate(out:Bytes, offset:Int, code:Int):Void {
		out.set(offset, 0xE0 | ((code >>> 12) & 0x0F));
		out.set(offset + 1, 0x80 | ((code >>> 6) & 0x3F));
		out.set(offset + 2, 0x80 | (code & 0x3F));
	}

	/** Formats a signed 32-bit integer in decimal, including `-2147483648`. */
	public static function intToString(value:Int):String
		return int64ToString(haxe.Int64.ofInt(value));

	/** Formats a signed 64-bit integer in decimal, including `-9223372036854775808`. */
	public static function int64ToString(value:haxe.Int64):String
		return formatUInt64(value < 0 ? -value : value, value < 0);

	/** Formats a 64-bit integer's bits as an unsigned decimal integer. */
	public static function uint64ToString(value:haxe.Int64):String
		return formatUInt64(value, false);

	static function formatUInt64(magnitude:haxe.Int64, negative:Bool):String {
		var high:haxe.Int64 = magnitude;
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
