package std.json;

import std.text.StringBuilder;
import std.text.TextCursor;
import std.text.TextIndex;

/**
 * Reads JSON text a token at a time, without building the values: what a decoder that wants only part of a document,
 * or its own types, reads with. `Json.parse` builds a `JsonValue` from one. It refuses what is not JSON as it reaches
 * it, a repeated field name in an object included unless asked to allow one, and arrays and objects nested more than `maxDepth` deep.
 *
 * ```haxe
 * var reader = new JsonReader('{"name": "x"}');
 * reader.next(); // ObjectStart
 * reader.next(); // Name("name")
 * reader.next(); // Text("x")
 * reader.next(); // ObjectEnd
 * reader.next(); // End
 * ```
 */
class JsonReader {
	final cursor:TextCursor;

	/** Per open container, whether it is an object. */
	final objects:Array<Bool> = [];

	/** Per open object depth, the names read in it; kept and reset as objects at that depth open. */
	final names:Array<NameSet> = [];

	/** Whether the container on top was just opened, so neither a comma nor its end has been read past an item. */
	var first = false;

	/** Whether a field's name was the last token, so its value comes next. */
	var afterName = false;

	var finished = false;
	var failure:Null<JsonError> = null;

	/**
	 * A reader of `text`, refusing arrays and objects nested more than `maxDepth` deep. With `allowDuplicates`, an object
	 * may repeat a field name, and each occurrence is read.
	 */
	public function new(text:String, final maxDepth:Int = 512, final allowDuplicates:Bool = false) {
		if (maxDepth < 0)
			throw Exception("the JSON depth limit is negative");
		cursor = TextCursor(text);
	}

	/** Where the next token starts, after white space. */
	public function index():TextIndex {
		skipSpace();
		return cursor.index();
	}

	/** The next token. */
	public function next():JsonToken {
		var stopped = failure;
		if (stopped != null)
			return Failed(stopped);
		skipSpace();
		if (finished)
			return cursor.atEnd() ? End : fail(Unexpected(cursor.index()));
		if (objects.length == 0)
			return readValue();
		var code = cursor.peek();
		if (objects[objects.length - 1]) {
			if (afterName) {
				afterName = false;
				return readValue();
			}
			if (code == "}".code && first)
				return close(ObjectEnd);
			if (!first) {
				if (code == "}".code)
					return close(ObjectEnd);
				if (!cursor.skip(",".code))
					return unexpected();
				skipSpace();
			}
			return readName();
		}
		if (code == "]".code && first)
			return close(ListEnd);
		if (!first) {
			if (code == "]".code)
				return close(ListEnd);
			if (!cursor.skip(",".code))
				return unexpected();
		}
		return readValue();
	}

	/** Moves past the value whose first token is `token`, with all it contains; the token that ends it, or a `Failed`. */
	public function skipValue(token:JsonToken):JsonToken {
		var depth = switch token {
			case ListStart, ObjectStart: 1;
			case _: 0;
		}
		while (depth > 0) {
			token = next();
			switch token {
				case ListStart, ObjectStart:
					depth++;
				case ListEnd, ObjectEnd:
					depth--;
				case Failed(_), End:
					return token;
				case _:
			}
		}
		return token;
	}

	function readValue():JsonToken {
		skipSpace();
		var code = cursor.peek();
		if (code == "{".code || code == "[".code) {
			if (objects.length >= maxDepth)
				return fail(TooDeep(cursor.index()));
			cursor.advance();
			var object = code == "{".code;
			objects.push(object);
			if (object) {
				var depth = objects.length - 1;
				while (names.length <= depth)
					names.push(NameSet());
				names[depth].reset();
			}
			first = true;
			return object ? ObjectStart : ListStart;
		}
		var token:Null<JsonToken> = if (code == '"'.code) {
			var text = readString();
			text == null ? null : Text(text);
		} else if (code == "-".code || isDigit(code))
			readNumber()
				else if (cursor.skipText("true"))
				JsonToken.Bool(true)
				else if (cursor.skipText("false"))
				JsonToken.Bool(false)
				else if (cursor.skipText("null"))
				JsonToken.Null
				else null;
		if (token == null)
			return failure == null ? unexpected() : stored();
		completed();
		return token;
	}

	function readName():JsonToken {
		var at = cursor.index();
		if (cursor.peek() != '"'.code)
			return unexpected();
		var name = readString();
		if (name == null)
			return stored();
		if (!allowDuplicates && !names[objects.length - 1].add(name))
			return fail(DuplicateField(name, at));
		skipSpace();
		if (!cursor.skip(":".code))
			return unexpected();
		afterName = true;
		first = false;
		return Name(name);
	}

	function close(token:JsonToken):JsonToken {
		cursor.advance();
		objects.pop();
		completed();
		return token;
	}

	/** A value has ended: the container around it is past its first item, or the document is read. */
	function completed():Void {
		first = false;
		if (objects.length == 0)
			finished = true;
	}

	/** The string at the cursor, or null after a failure. */
	function readString():Null<String> {
		cursor.advance();
		var start = cursor.index();
		cursor.skipWhile(code -> code != '"'.code && code != "\\".code && code >= 0x20);
		if (cursor.peek() == '"'.code) {
			var plain = cursor.sliceFrom(start);
			cursor.advance();
			return plain;
		}
		var builder = StringBuilder();
		builder.append(cursor.sliceFrom(start));
		while (true) {
			var at = cursor.index(), code = cursor.advance();
			if (code == '"'.code)
				return builder.toString();
			if (code == "\\".code) {
				var escaped = readEscape(at);
				if (escaped < 0)
					return null;
				builder.appendChar(escaped);
			} else if (code < 0) {
				failure = UnexpectedEnd;
				return null;
			} else if (code < 0x20) {
				failure = Unexpected(at);
				return null;
			} else
				builder.appendChar(code);
		}
	}

	/** The code point the escape at `at` stands for, a `\u` surrogate pair being one; or -1 after a failure. */
	function readEscape(at:TextIndex):Int {
		var code = cursor.advance();
		if (code == '"'.code || code == "\\".code || code == "/".code)
			return code;
		if (code == "b".code)
			return 8;
		if (code == "f".code)
			return 12;
		if (code == "n".code)
			return 10;
		if (code == "r".code)
			return 13;
		if (code == "t".code)
			return 9;
		if (code != "u".code) {
			failure = code < 0 ? UnexpectedEnd : Unexpected(at);
			return -1;
		}
		var unit = readHex();
		if (unit < 0)
			return -1;
		if (unit < 0xD800 || unit > 0xDFFF)
			return unit;
		// A lone surrogate is no code point, so it cannot be in a string.
		if (unit >= 0xDC00 || !cursor.skipText("\\u")) {
			failure = Unexpected(at);
			return -1;
		}
		var low = readHex();
		if (low < 0)
			return -1;
		if (low < 0xDC00 || low > 0xDFFF) {
			failure = Unexpected(at);
			return -1;
		}
		return 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
	}

	/** Four hexadecimal digits, or -1 after a failure. */
	function readHex():Int {
		var value = 0;
		for (_ in 0...4) {
			var code = cursor.peek(),
				digit = isDigit(code) ? code - "0".code : code >= "a".code && code <= "f".code ? code - "a".code + 10
					: code >= "A".code && code <= "F".code ? code - "A".code + 10 : -1;
			if (digit < 0) {
				failure = cursor.atEnd() ? UnexpectedEnd : Unexpected(cursor.index());
				return -1;
			}
			cursor.advance();
			value = value * 16 + digit;
		}
		return value;
	}

	/** `-? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?`, as JSON writes a number; null after a failure. */
	function readNumber():Null<JsonToken> {
		var start = cursor.index();
		cursor.skip("-".code);
		if (!cursor.skip("0".code) && !digits())
			return null;
		var integer = true;
		if (cursor.skip(".".code)) {
			integer = false;
			if (!digits())
				return null;
		}
		if (cursor.skip("e".code) || cursor.skip("E".code)) {
			integer = false;
			if (!cursor.skip("+".code))
				cursor.skip("-".code);
			if (!digits())
				return null;
		}
		var text = cursor.sliceFrom(start);
		if (integer)
			if (Int64.parse(text) is Ok(value)) {
				return Integer(value);
			}
		return switch Float.parse(text) {
			case Ok(value) if (value.isFinite()): Number(value);
			case _:
				failure = NumberOutOfRange(start);
				null;
		}
	}

	/** Moves past one or more digits; false after a failure when there are none. */
	function digits():Bool {
		if (!isDigit(cursor.peek())) {
			failure = cursor.atEnd() ? UnexpectedEnd : Unexpected(cursor.index());
			return false;
		}
		cursor.skipWhile(isDigit);
		return true;
	}

	function skipSpace():Void
		cursor.skipWhile(code -> code == " ".code || code == "\n".code || code == "\r".code || code == "\t".code);

	function unexpected():JsonToken
		return fail(cursor.atEnd() ? UnexpectedEnd : Unexpected(cursor.index()));

	/** The failure a helper stored before answering null. */
	function stored():JsonToken {
		var error = failure;
		if (error == null)
			throw Exception("a JSON read stopped without a failure");
		return Failed(error);
	}

	function fail(error:JsonError):JsonToken {
		failure = error;
		return Failed(error);
	}

	static function isDigit(code:Int):Bool
		return code >= "0".code && code <= "9".code;
}

/** The names of one object's fields: walked while few, through a map once there are more. */
private class NameSet {
	static inline final SCAN_LIMIT = 8;

	final names:Array<String> = [];
	var index:Null<Map<String, Bool>> = null;

	public function new() {}

	public function reset():Void {
		names.truncate(0);
		index = null;
	}

	/** Adds `name`; false when it is already in the set. */
	public function add(name:String):Bool {
		var lookup = index;
		if (lookup != null) {
			if (lookup.exists(name))
				return false;
			lookup[name] = true;
			return true;
		}
		for (known in names)
			if (known == name)
				return false;
		names.push(name);
		if (names.length > SCAN_LIMIT) {
			lookup = Map();
			for (known in names)
				lookup[known] = true;
			index = lookup;
		}
		return true;
	}
}
