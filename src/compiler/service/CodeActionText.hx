package compiler.service;

import std.bytes.Bytes;
import std.text.StringBuilder;

/** Byte-indexed UTF-8 text helpers for code-action edits (source spans are UTF-8 byte offsets). */
class CodeActionText {
	public static inline function len(text:String):Int
		return text.byteLength();

	public static inline function isEmpty(text:String):Bool
		return text.isEmpty();

	public static inline function byteAt(text:String, offset:Int):Int
		return text.utf8Bytes().get(offset);

	public static function find(text:String, needle:String, from:Int = 0):Int {
		var hay = text.utf8Bytes(), n = needle.utf8Bytes();
		var hLen = hay.length, nLen = n.length;
		if (nLen == 0)
			return from <= hLen ? from : hLen;
		if (from < 0)
			from = 0;
		var limit = hLen - nLen;
		var i = from;
		var first = n.get(0);
		while (i <= limit) {
			if (hay.get(i) == first) {
				var ok = true;
				for (j in 1...nLen)
					if (hay.get(i + j) != n.get(j)) {
						ok = false;
						break;
					}
				if (ok)
					return i;
			}
			i++;
		}
		return -1;
	}

	public static function findLast(text:String, needle:String, ?before:Int):Int {
		var hay = text.utf8Bytes(), n = needle.utf8Bytes();
		var hLen = hay.length, nLen = n.length;
		if (nLen == 0)
			return before == null ? hLen : (before > hLen ? hLen : before);
		var limit = hLen - nLen;
		var start = before == null ? limit : (before > limit ? limit : before);
		if (start < 0)
			return -1;
		var first = n.get(0);
		var i = start;
		while (i >= 0) {
			if (hay.get(i) == first) {
				var ok = true;
				for (j in 1...nLen)
					if (hay.get(i + j) != n.get(j)) {
						ok = false;
						break;
					}
				if (ok)
					return i;
			}
			i--;
		}
		return -1;
	}

	public static function substr(text:String, pos:Int, ?count:Int):String {
		var bytes = text.utf8Bytes();
		var total = bytes.length;
		if (pos < 0)
			pos = 0;
		if (pos >= total)
			return "";
		var end = count == null ? total : pos + count;
		if (end > total)
			end = total;
		if (end <= pos)
			return "";
		var out = Bytes.alloc(end - pos);
		for (i in pos...end)
			out.set(i - pos, bytes.get(i));
		return out.toString();
	}

	public static function substring(text:String, start:Int, ?end:Int):String {
		var bytes = text.utf8Bytes();
		var total = bytes.length;
		var s = start < 0 ? 0 : start;
		var e = end == null ? total : end;
		if (e < 0)
			e = 0;
		if (s > e) {
			var tmp = s;
			s = e;
			e = tmp;
		}
		if (s >= total)
			return "";
		if (e > total)
			e = total;
		return substr(text, s, e - s);
	}
}
