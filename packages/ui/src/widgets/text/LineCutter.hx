package haxeon.ui.widgets.text;

import haxeon.editor.TextDocument.TextDocumentBuffer;
import haxeon.editor.TextOffsetMap;
import haxeon.ui.TextStyle.TextDirection;
import std.bytes.Bytes;
import std.text.StringBuilder;

/**
 * Splits pathological long lines (e.g. minified JS/JSON or huge single-line files)
 * into bounded pieces shaped separately while preserving base bidi direction and
 * grapheme/shaping safety at cut boundaries.
 */
class LineCutter {
	/** Lines longer than this many code points are cut into bounded pieces. */
	public static inline final threshold:Int = 8192;

	/** Target code-point length for each piece. */
	public static inline final target:Int = 4096;

	/** Edited pieces shorter than this merge with an adjacent piece of the same line. */
	public static inline final minimum:Int = 1024;

	static inline final search:Int = 1024;
	static inline final context:Int = 8;
	static inline final directionScan:Int = 65536;

	/**
	 * Computes piece lengths covering `characters` code points starting at `start`.
	 *
	 * Prefers whitespace boundaries, then break/delimiter opportunities, then strong
	 * characters matching `direction`, then any grapheme boundary. Optional `safe`
	 * callback can further veto unsafe shaping seams at an absolute document offset.
	 */
	public static function cut(document:TextDocumentBuffer, start:Int, characters:Int,
			direction:TextDirection, ?safe:(Int) -> Bool):Array<Int> {
		var sign = direction == TextDirection.Rtl ? -1 : 1;
		var counts:Array<Int> = [];
		var previous = 0;
		while (characters - previous > threshold) {
			var next = nextCut(document, start, previous + target, characters, sign, safe);
			counts.push(next - previous);
			previous = next;
		}
		counts.push(characters - previous);
		return counts;
	}

	/**
	 * Determines the paragraph's base direction from its first strong directional
	 * character (scanning up to `directionScan` code points); defaults to `Ltr`.
	 */
	public static function baseDirection(document:TextDocumentBuffer, start:Int,
			characters:Int):TextDirection {
		var scanned = 0;
		var limit = characters < directionScan ? characters : directionScan;
		while (scanned < limit) {
			var count = limit - scanned < 512 ? limit - scanned : 512;
			var codes = decode(document.sliceCodepoints(start + scanned, start + scanned + count));
			for (code in codes) {
				var strength = strong(code);
				if (strength != 0)
					return strength < 0 ? TextDirection.Rtl : TextDirection.Ltr;
			}
			scanned += count;
		}
		return TextDirection.Ltr;
	}

	/** Returns -1 for strong right-to-left, 1 for strong left-to-right, and 0 for weak/neutral code points. */
	public static function strong(code:Int):Int {
		if (code < 0x80)
			return (code >= 0x41 && code <= 0x5a) || (code >= 0x61 && code <= 0x7a) ? 1 : 0;
		if ((code >= 0x5d0 && code <= 0x5ff) || (code >= 0x620 && code <= 0x64a)
			|| (code >= 0x66e && code <= 0x6d5) || (code >= 0x6fa && code <= 0x6ff)
			|| (code >= 0x700 && code <= 0x7ff && code != 0x70f) || (code >= 0x8a0 && code <= 0x8c9)
			|| (code >= 0xfb1d && code <= 0xfdff) || (code >= 0xfe70 && code <= 0xfefc)
			|| (code >= 0x10800 && code <= 0x10fff) || (code >= 0x1e800 && code <= 0x1efff)) {
			return -1;
		}
		if ((code >= 0xc0 && code <= 0x2af && code != 0xd7 && code != 0xf7)
			|| (code >= 0x370 && code <= 0x58f && code != 0x37e) || (code >= 0x900 && code <= 0x1fff)
			|| (code >= 0x3040 && code <= 0xd7ff) || (code >= 0xf900 && code <= 0xfaff)
			|| (code >= 0xff21 && code <= 0xff3a) || (code >= 0xff41 && code <= 0xff5a)
			|| (code >= 0x20000 && code <= 0x3ffff)) {
			return 1;
		}
		return 0;
	}

	static function nextCut(document:TextDocumentBuffer, start:Int, center:Int, characters:Int,
			sign:Int, safe:Null<(Int) -> Bool>):Int {
		var low = (center - search).max(1);
		var high = (center + search).min(characters - 1);
		var base = (low - context).max(0);
		var limit = (high + context).min(characters);
		var codes = decode(document.sliceCodepoints(start + base, start + limit));
		for (tier in 0...4) {
			for (distance in 0...search + 1) {
				for (side in 0...2) {
					if (distance == 0 && side == 1)
						continue;
					var position = side == 0 ? center - distance : center + distance;
					if (position < low || position > high)
						continue;
					var index = position - base;
					if (index < 1 || index >= codes.length)
						continue;
					var before = codes[index - 1];
					var after = codes[index];
					if (!acceptable(tier, before, after, sign) || !boundary(codes, index))
						continue;
					var plain = before == 0x20 && after < 0x80;
					if (!plain) {
						if (!isShapingSafe(before, after))
							continue;
						if (safe != null && !safe(start + position))
							continue;
					}
					return position;
				}
			}
		}
		// Fallback: find the nearest grapheme boundary to `center`.
		for (distance in 0...search + 1) {
			for (side in 0...2) {
				if (distance == 0 && side == 1)
					continue;
				var position = side == 0 ? center - distance : center + distance;
				if (position < low || position > high)
					continue;
				var index = position - base;
				if (index >= 1 && index < codes.length && boundary(codes, index))
					return position;
			}
		}
		return center;
	}

	static function acceptable(tier:Int, before:Int, after:Int, sign:Int):Bool {
		if (tier == 0)
			return isSpace(before) && !isSpace(after);
		if (tier == 1) {
			return (isIdeograph(before) && isIdeograph(after)) || before == 0x2d
				|| (before >= 0x2010 && before <= 0x2014) || before == 0x2c || before == 0x3b
				|| before == 0x7d || before == 0x5d || before == 0x29;
		}
		if (tier == 2)
			return strong(before) == sign && strong(after) == sign;
		return true;
	}

	/** Avoids cutting inside cursive-joining runs (Arabic/Syriac/N'Ko/Mongolian) or joiner controls. */
	static function isShapingSafe(before:Int, after:Int):Bool {
		if (before == 0x200c || before == 0x200d || after == 0x200c || after == 0x200d)
			return false;
		if (isCursive(before) && isCursive(after))
			return false;
		return true;
	}

	static function isCursive(code:Int):Bool
		return (code >= 0x0600 && code <= 0x077f) || (code >= 0x07c0 && code <= 0x07ff)
			|| (code >= 0x0840 && code <= 0x08ff) || (code >= 0x1800 && code <= 0x18af);

	static function boundary(codes:Array<Int>, index:Int):Bool {
		var before = codes[index - 1];
		var after = codes[index];
		if (before < 0x80 && after < 0x80)
			return before != 0x0d || after != 0x0a;
		var first = index > 16 ? index - 16 : 0;
		var last = index + 16 < codes.length ? index + 16 : codes.length;
		var window = StringBuilder();
		for (position in first...last)
			window.appendChar(codes[position]);
		return TextOffsetMap(window.toString()).isGraphemeBoundary(index - first);
	}

	static function isSpace(code:Int):Bool
		return code == 0x20 || code == 0x09 || code == 0xa0 || (code >= 0x2000 && code <= 0x200a)
			|| code == 0x3000 || code == 0x202f;

	static function isIdeograph(code:Int):Bool
		return (code >= 0x3040 && code <= 0x30ff) || (code >= 0x3400 && code <= 0x9fff)
			|| (code >= 0xf900 && code <= 0xfaff) || (code >= 0x20000 && code <= 0x2fa1f);

	static function decode(value:String):Array<Int> {
		var result:Array<Int> = [];
		if (value.isEmpty())
			return result;
		var bytes = Bytes.ofString(value);
		var index = 0;
		while (index < bytes.length) {
			var first = bytes.get(index);
			if (first < 0x80) {
				result.push(first);
				index++;
			} else if (first < 0xe0) {
				result.push(((first & 0x1f) << 6) | (bytes.get(index + 1) & 0x3f));
				index += 2;
			} else if (first < 0xf0) {
				result.push(((first & 0x0f) << 12) | ((bytes.get(index + 1) & 0x3f) << 6)
					| (bytes.get(index + 2) & 0x3f));
				index += 3;
			} else {
				result.push(((first & 0x07) << 18) | ((bytes.get(index + 1) & 0x3f) << 12)
					| ((bytes.get(index + 2) & 0x3f) << 6) | (bytes.get(index + 3) & 0x3f));
				index += 4;
			}
		}
		return result;
	}
}
