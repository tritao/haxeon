package std.text;

import runtime.NumberText;
import std.bytes.Bytes;
import std.bytes.BytesBounds.outsideBounds;
import std.bytes.BytesView;
import std.text.Storage;

/**
 * UTF-8 text read where its bytes lie: all or part of a `String` (`text.view()`), or of `Bytes`, a mapped file, an arena's
 * allocation or a network buffer, through a `BytesView` (`StringView.ofUtf8`). Making, slicing, trimming, comparing and passing
 * one copies no byte and makes no object, so a parser or a router can be `@:noGc`; only `toString()` allocates. Positions and
 * lengths count bytes.
 *
 * The bytes are taken as they are: nothing checks that they are UTF-8, and `slice` may cut a character in two. Looking for an
 * ASCII byte, trimming, and comparing whole texts are right in any UTF-8 text, as no byte of a longer character is ASCII.
 *
 * A borrowed view (`@:borrowedView`): it stays in locals, arguments and results, and cannot be stored, or read after its memory
 * ended where the compiler sees that (E1037). One of a `String` is held to the same rules, though its memory never ends: it
 * holds the `String` itself, which the collector keeps, and reads through it, never through an address that would outlive a
 * collection.
 */
@:borrowedView
struct StringView {
	/** What the text is in when it is a `String`'s; `bytes` is then null. */
	final text:Null<String>;

	/** What the text is read through when it is a `BytesView`'s: whoever ends its memory leaves it empty. */
	final bytes:Null<Bytes>;

	/** Where in `text` or `bytes` the view starts. */
	final offset:Int;

	/** The number of bytes. */
	final length:Int;

	@:noGc internal function new(text:Null<String>, bytes:Null<Bytes>, offset:Int, length:Int) {
		this.text = text;
		this.bytes = bytes;
		this.offset = offset;
		this.length = length;
	}

	/** The text of the String `text`, which `text.view()` also gives. */
	@:noGc public static inline function ofString(text:String):StringView
		return StringView(text, null, 0, Storage.byteLength(text));

	/** The text whose UTF-8 is `bytes`. */
	@:noGc public static inline function ofUtf8(bytes:BytesView):StringView
		return StringView(null, bytes.bytes, bytes.offset, bytes.length);

	/**
	 * The text's bytes, as a view of the same memory. The view of a `String` has none to give, as a `BytesView` reads `Bytes`:
	 * it throws. `Bytes.ofString(text.toString())` makes a copy.
	 */
	@:noGc public inline function asView():BytesView {
		var owner = bytes;
		if (owner == null)
			noBytesView();
		return BytesView(owner, offset, length);
	}

	/** The number of bytes. */
	@:noGc public inline function byteLength():Int
		return length;

	/** Whether there is no text. */
	@:noGc public inline function isEmpty():Bool
		return length == 0;

	/** The byte at `index`; one outside the text throws. */
	@:noGc public inline function byteAt(index:Int):Int {
		var owner = bytes;
		if (owner != null)
			return BytesView(owner, offset, length).get(index);
		if (index < 0 || index >= length)
			outsideBounds();
		return Storage.byteAt(source(), offset + index);
	}

	/** The `length` bytes from `start`, as a view of the same memory; a range outside the text throws. */
	@:noGc public inline function slice(start:Int, count:Int):StringView {
		if (start < 0 || count < 0 || start > length - count)
			outsideBounds();
		return StringView(text, bytes, offset + start, count);
	}

	/** The text without the ASCII whitespace (space, tab, line feed, vertical tab, form feed, carriage return) around it. */
	@:noGc public function trim():StringView {
		var start = leadingSpace(this), end = trailingEnd(this, start);
		return slice(start, end - start);
	}

	/** The text without the ASCII whitespace it starts with. */
	@:noGc public function trimLeft():StringView {
		var start = leadingSpace(this);
		return slice(start, length - start);
	}

	/** The text without the ASCII whitespace it ends with. */
	@:noGc public function trimRight():StringView
		return slice(0, trailingEnd(this, 0));

	/** Whether the text starts with `prefix`. */
	@:noGc public function startsWith(prefix:StringView):Bool
		return length >= prefix.length && matches(this, 0, prefix);

	/** Whether the text ends with `suffix`. */
	@:noGc public function endsWith(suffix:StringView):Bool {
		var at = length - suffix.length;
		return at >= 0 && matches(this, at, suffix);
	}

	/** Whether the two are the same bytes. */
	@:noGc public function equals(other:StringView):Bool
		return length == other.length && matches(this, 0, other);

	/** Whether the text starts with the String `prefix`: `startsWith(prefix.view())`. */
	@:noGc public inline function startsWithLiteral(prefix:String):Bool
		return startsWith(ofString(prefix));

	/** Whether the text ends with the String `suffix`: `endsWith(suffix.view())`. */
	@:noGc public inline function endsWithLiteral(suffix:String):Bool
		return endsWith(ofString(suffix));

	/** Whether the text is that of the String `text`: `equals(text.view())`. */
	@:noGc public inline function equalsLiteral(text:String):Bool
		return equals(ofString(text));

	/** Where the first byte `byte` is; -1 when there is none. */
	@:noGc public function indexOfByte(byte:Int):Int {
		for (index in 0...length)
			if (byteAt(index) == byte)
				return index;
		return -1;
	}

	/**
	 * The `Int` the whole text is, as `Int.parse` reads one in decimal: an optional sign, then digits. `invalid` for any other
	 * text, an empty one and a number outside the 32-bit range among them.
	 */
	@:noGc public function parseInt(invalid:Int):Int {
		var at = 0, negative = false;
		if (length > 0 && isSign(byteAt(0))) {
			negative = byteAt(0) == "-".code;
			at = 1;
		}
		if (at == length)
			return invalid;
		// Counted down from zero, as the least Int has no positive counterpart.
		var value = 0, least = negative ? -0x7FFFFFFF - 1 : -0x7FFFFFFF;
		while (at < length) {
			var code = byteAt(at++);
			if (!isDigit(code))
				return invalid;
			var digit = code - "0".code;
			if (value < -214748364)
				return invalid;
			value *= 10;
			if (value < least + digit)
				return invalid;
			value -= digit;
		}
		return negative ? value : -value;
	}

	/**
	 * The `Float` the whole text is, rounded to the nearest, as `Float.parse` reads one: an optional sign, then digits with an
	 * optional `.` and fraction and an optional exponent, or `inf`, `infinity` or `nan` in any case. NaN for any other text, and
	 * for a number too large to be finite.
	 */
	@:noGc public function parseFloat():Float {
		var start = length > 0 && isSign(byteAt(0)) ? 1 : 0;
		if (isWord(this, start, "inf") || isWord(this, start, "infinity"))
			return byteAt(0) == "-".code ? Float.NEGATIVE_INFINITY : Float.POSITIVE_INFINITY;
		var at = skipDigits(this, start), digits = at - start;
		if (at < length && byteAt(at) == ".".code) {
			var fraction = at + 1;
			at = skipDigits(this, fraction);
			digits += at - fraction;
		}
		if (digits == 0)
			return Float.NaN;
		if (at < length && (byteAt(at) == "e".code || byteAt(at) == "E".code)) {
			var exponent = at + 1;
			if (exponent < length && isSign(byteAt(exponent)))
				exponent++;
			at = skipDigits(this, exponent);
			if (at == exponent)
				return Float.NaN;
		}
		if (at < length)
			return Float.NaN;
		var owner = bytes;
		var value = owner != null
			? NumberText.parseFloatBytes(owner, offset, length) : NumberText.parseFloatRange(source(), offset,
			length);
		return value.isFinite() ? value : Float.NaN;
	}

	/**
	 * The text as a `String` to keep. The view of a whole `String` gives that `String`; any other copies the text: this
	 * allocates.
	 */
	public function toString():String {
		var owner = bytes;
		if (owner != null)
			return BytesView(owner, offset, length).getString(0, length);
		if (length == 0)
			return "";
		var whole = source(), end = offset + length;
		if (offset == 0 && length == Storage.byteLength(whole))
			return whole;
		// A part that cuts a character in two reads as the same bytes do from `Bytes`.
		return Storage.isBoundary(whole, offset) && Storage.isBoundary(whole, end) ? Storage.slice(whole, offset,
			end) : Bytes.ofString(whole).getString(offset, length);
	}

	/** The `String` of a view that has no `Bytes`, asked for where the view has bytes to read. */
	@:noGc inline function source():String {
		var found = text;
		if (found == null)
			outsideBounds();
		return found;
	}
}

@:noReturn @:noGc internal function noBytesView():Void
	throw Exception("a String's StringView has no BytesView");

@:noGc internal inline function isSpace(code:Int):Bool
	return code == " ".code || code >= 9 && code <= 13;

@:noGc internal inline function isDigit(code:Int):Bool
	return code >= "0".code && code <= "9".code;

@:noGc internal inline function isSign(code:Int):Bool
	return code == "+".code || code == "-".code;

/** Where the first byte that is no space is, or the end. */
@:noGc internal function leadingSpace(text:StringView):Int {
	var at = 0;
	while (at < text.length && isSpace(text.byteAt(at)))
		at++;
	return at;
}

/** The end of the last byte from `start` that is no space, or `start`. */
@:noGc internal function trailingEnd(text:StringView, start:Int):Int {
	var end = text.length;
	while (end > start && isSpace(text.byteAt(end - 1)))
		end--;
	return end;
}

/** The end of the digits from `at`. */
@:noGc internal function skipDigits(text:StringView, at:Int):Int {
	var end = at;
	while (end < text.length && isDigit(text.byteAt(end)))
		end++;
	return end;
}

/** Whether the bytes of `part` are at `at`, where they fit. */
@:noGc internal function matches(text:StringView, at:Int, part:StringView):Bool {
	// Two Strings' bytes are the runtime's to compare, where the part starts its own.
	var source = text.text, needle = part.text;
	if (source != null && needle != null && part.offset == 0)
		return Storage.matchesAt(source, needle, text.offset + at, part.length);
	for (index in 0...part.length)
		if (text.byteAt(at + index) != part.byteAt(index))
			return false;
	return true;
}

/** Whether the bytes from `start` to the end are the lower-case ASCII `word` in any case. */
@:noGc internal function isWord(text:StringView, start:Int, word:String):Bool {
	if (text.length - start != Storage.byteLength(word))
		return false;
	for (index in 0...text.length - start) {
		var code = text.byteAt(start + index);
		if ((code >= "A".code && code <= "Z".code ? code + 32 : code) != Storage.byteAt(word, index))
			return false;
	}
	return true;
}
