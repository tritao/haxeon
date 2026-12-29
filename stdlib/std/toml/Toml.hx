// @lint:off unused-imports: codec reader/wire helpers are preloaded for compiler-generated Toml.decode
package std.toml;

import std.text.Storage;
import std.text.StringBuilder;
import std.toml.TomlCodecReader;
import std.toml.TomlDateTime.TomlDateTimeKind;
import std.wire.WireError;
import std.wire.WireFailure;

/*
 * TOML 1.0 documents read into `TomlTable`s and written from them, called as `Toml.parse(text)` after
 * `import std.toml.Toml;`.
 */

/**
 * The table the TOML document `text` holds, its keys in the order the document wrote them. Arrays and inline tables
 * nested more than `maxDepth` deep, and headers or dotted keys of more than `maxDepth` parts, are refused. The `Err`
 * says where the text stops being TOML 1.0.
 */
function parse(text:String, maxDepth:Int = 128):Result<TomlTable, TomlError> {
	if (maxDepth < 1)
		throw Exception("the TOML depth limit is below 1");
	var reader = TomlReader(text, maxDepth);
	try {
		return Ok(reader.document());
	} catch (failure:TomlFailure) {
		return Err(failure.error);
	}
}

/**
 * `table` as a TOML document. Its tables become `[section]`s, and a table in a section that holds further tables a
 * `[section.name]`; any other table is an inline table, so a `dependencies` table holding `a = {path = "../a"}` prints
 * as `[dependencies]` then `a = { path = "../a" }`. Keys print in the table's order, quoted only when they must be.
 */
function stringify(table:TomlTable):String {
	var writer = TomlWriter();
	writer.document(table, [], true);
	return writer.toString();
}

/** Decodes a TOML document into a typed value, or gives why the document does not match. Haxeon generates the codec from the expected result type. */
extern function decode<T>(text:String):Result<T, WireError>;

/** `value` as TOML writes it after `key = `, a table as an inline table (`TomlValue.toString`). */
internal function stringifyValue(value:TomlValue):String {
	var writer = TomlWriter();
	writer.write(value);
	return writer.toString();
}

/** `name` as a key of a document: bare when TOML allows it, quoted otherwise. */
internal function stringifyKey(name:String):String {
	var writer = TomlWriter();
	writer.key(name);
	return writer.toString();
}

/** The date or time `text` is, alone (`TomlDateTime.parse`). */
internal function parseDateTime(text:String):Result<TomlDateTime, TomlError> {
	var reader = TomlReader(text, 1);
	try {
		return Ok(reader.dateTimeOnly());
	} catch (failure:TomlFailure) {
		return Err(failure.error);
	}
}

/**
 * Reads a TOML document's UTF-8 bytes, so it costs the same on every target. It fails by throwing a `TomlFailure`,
 * which `parse` turns into its `Err`.
 */
private class TomlReader {
	final length:Int;
	var position = 0;

	/** How many arrays and inline tables are open around the value being read. */
	var depth = 0;

	public function new(final text:String, final maxDepth:Int) {
		length = Storage.end(text);
	}

	public function document():TomlTable {
		var root = OpenTable(Defined), current = root;
		while (true) {
			skipSpace();
			if (position >= length)
				break;
			var code = at(position);
			if (code == "[".code)
				current = header(root);
			else if (code != "#".code && code != "\n".code && code != "\r".code)
				keyValue(current);
			endLine();
		}
		return root.toTable();
	}

	/** The text read as one date or time and nothing else. */
	public function dateTimeOnly():TomlDateTime {
		if (!isDigit(at(0)) || !isDigit(at(1)))
			throw error("invalid date or time", 0);
		var value = dateTime();
		if (position != length)
			throw error("invalid date or time", 0);
		return value;
	}

	/** `[a.b]` or `[[a.b]]`: the table the following keys go in. */
	function header(root:OpenTable):OpenTable {
		position++;
		var array = at(position) == "[".code;
		if (array)
			position++;
		skipSpace();
		var start = position, keys = key();
		skipSpace();
		expect("]".code, array ? "expected ]] after the table name" : "expected ] after the table name");
		if (array)
			expect("]".code, "expected ]] after the table name");
		var table = root;
		for (index in 0...keys.length - 1)
			table = descend(table, keys[index], start, false);
		var name = keys[keys.length - 1];
		if (array) {
			var element = OpenTable(Defined);
			switch table.entries.get(name) {
				case null:
					table.add(name, Tables([element]));
				case Tables(list):
					list.push(element);
				case _:
					throw error('"${keys.join(".")}" is already defined, not as an array of tables', start);
			}
			return element;
		}
		switch table.entries.get(name) {
			case null:
				var defined = OpenTable(Defined);
				table.add(name, Child(defined));
				return defined;
			case Child(existing) if (existing.origin == Implicit):
				existing.origin = Defined;
				return existing;
			case _:
				throw error('"${keys.join(".")}" is already defined', start);
		}
	}

	/** The table `name` in `table` that a header's or a dotted key's path goes through, made when it is missing. */
	function descend(table:OpenTable, name:String, start:Int, dotted:Bool):OpenTable {
		switch table.entries.get(name) {
			case null:
				var child = OpenTable(dotted ? Dotted : Implicit);
				table.add(name, Child(child));
				return child;
			case Child(child):
				if (child.origin == Frozen || dotted && child.origin == Defined)
					throw error('table "$name" cannot be extended here', start);
				if (dotted)
					child.origin = Dotted;
				return child;
			case Tables(list) if (!dotted):
				return list[list.length - 1];
			case _:
				throw error('"$name" is already defined as a value', start);
		}
	}

	/** `a.b = value` in `table`. */
	function keyValue(table:OpenTable):Void {
		var start = position, keys = key();
		skipSpace();
		expect("=".code, "expected = after a key");
		skipSpace();
		var value = value();
		for (index in 0...keys.length - 1)
			table = descend(table, keys[index], start, true);
		var name = keys[keys.length - 1];
		if (table.entries.exists(name))
			throw error('key "${keys.join(".")}" is defined twice', start);
		table.add(name, value);
	}

	function key():Array<String> {
		var start = position, keys:Array<String> = [];
		while (true) {
			keys.push(simpleKey());
			if (keys.length > maxDepth)
				throw error('a key has more than $maxDepth parts', start);
			skipSpace();
			if (at(position) != ".".code)
				return keys;
			position++;
			skipSpace();
		}
	}

	function simpleKey():String {
		var code = at(position);
		if (code == '"'.code)
			return basicString();
		if (code == "'".code)
			return literalString();
		var start = position;
		while (position < length && isBareKey(at(position)))
			position++;
		if (position == start)
			throw error(position >= length ? "expected a key, found the end of the document" : "expected a key", start);
		return Storage.slice(text, start, position);
	}

	function value():Entry {
		if (position >= length)
			throw error("expected a value, found the end of the document", position);
		return switch at(position) {
			case "[".code: Value(array());
			case "{".code: Child(inlineTable());
			case _: Value(scalar());
		}
	}

	/** A value inside an array, where an inline table is already a finished table. */
	function element():TomlValue
		return switch value() {
			case Value(value): value;
			case Child(table): Table(table.toTable());
			case Tables(_): throw error("unexpected array of tables", position);
		}

	function scalar():TomlValue {
		var code = at(position);
		if (code == '"'.code)
			return String(startsWith('"""') ? multiLineBasicString() : basicString());
		if (code == "'".code)
			return String(startsWith("'''") ? multiLineLiteralString() : literalString());
		if (startsWith("true") && !isBareKey(at(position + 4))) {
			position += 4;
			return Bool(true);
		}
		if (startsWith("false") && !isBareKey(at(position + 5))) {
			position += 5;
			return Bool(false);
		}
		if (isDigit(code) && isDigit(at(position + 1))) {
			if (isDigit(at(position + 2)) && isDigit(at(position + 3)) && at(position + 4) == "-".code)
				return DateTime(dateTime());
			if (at(position + 2) == ":".code)
				return DateTime(dateTime());
		}
		return number();
	}

	function enter(start:Int):Void {
		if (++depth > maxDepth)
			throw error('arrays and inline tables nest more than $maxDepth deep', start);
	}

	function array():TomlValue {
		enter(position);
		position++;
		var items:Array<TomlValue> = [];
		while (true) {
			skipBlank();
			if (at(position) == "]".code) {
				position++;
				depth--;
				return Array(items);
			}
			items.push(element());
			skipBlank();
			var code = at(position);
			if (code == ",".code)
				position++;
			else if (code != "]".code)
				throw error("expected , or ] in an array", position);
		}
	}

	/** `{a = 1, b.c = 2}`, on one line and closed for good: neither headers nor later keys add to it. */
	function inlineTable():OpenTable {
		enter(position);
		position++;
		var table = OpenTable(Defined);
		skipSpace();
		if (at(position) == "}".code) {
			position++;
			depth--;
			table.freeze();
			return table;
		}
		while (true) {
			skipSpace();
			keyValue(table);
			skipSpace();
			var code = at(position);
			position++;
			if (code == "}".code) {
				depth--;
				table.freeze();
				return table;
			}
			if (code != ",".code)
				throw error("expected , or } in an inline table", position - 1);
		}
	}

	function basicString():String {
		var start = position;
		position++;
		var output = StringBuilder(), run = position;
		while (true) {
			if (position >= length)
				throw error("unterminated string", start);
			var code = at(position);
			if (code == '"'.code) {
				output.append(Storage.slice(text, run, position));
				position++;
				return output.toString();
			}
			if (code == "\\".code) {
				output.append(Storage.slice(text, run, position));
				escape(output);
				run = position;
			} else if (code == "\n".code || code == "\r".code) {
				throw error('a basic string cannot span lines; use """ for a multi-line string', position);
			} else {
				checkCharacter(code);
				position++;
			}
		}
	}

	function multiLineBasicString():String {
		var start = position;
		position += 3;
		skipFirstNewline();
		var output = StringBuilder(), run = position;
		while (true) {
			if (position >= length)
				throw error("unterminated multi-line string", start);
			var code = at(position);
			if (code == '"'.code && startsWith('"""')) {
				output.append(Storage.slice(text, run, position));
				return closeMultiLine(output, '"'.code);
			}
			if (code == "\\".code) {
				output.append(Storage.slice(text, run, position));
				if (!lineEndingBackslash())
					escape(output);
				run = position;
			} else
				multiLineCharacter(code);
		}
	}

	function literalString():String {
		var start = position;
		position++;
		var run = position;
		while (true) {
			if (position >= length)
				throw error("unterminated string", start);
			var code = at(position);
			if (code == "'".code) {
				position++;
				return Storage.slice(text, run, position - 1);
			}
			if (code == "\n".code || code == "\r".code)
				throw error("a literal string cannot span lines; use ''' for a multi-line string", position);
			checkCharacter(code);
			position++;
		}
	}

	function multiLineLiteralString():String {
		var start = position;
		position += 3;
		skipFirstNewline();
		var run = position;
		while (true) {
			if (position >= length)
				throw error("unterminated multi-line string", start);
			var code = at(position);
			if (code == "'".code && startsWith("'''")) {
				var output = StringBuilder();
				output.append(Storage.slice(text, run, position));
				return closeMultiLine(output, "'".code);
			}
			multiLineCharacter(code);
		}
	}

	/** At the first of three or more closing quotes: up to two more belong to the string (`""""a""""`). */
	function closeMultiLine(output:StringBuilder, quote:Int):String {
		var count = 0;
		while (at(position + count) == quote)
			count++;
		if (count > 5)
			throw error("too many quotes at the end of a multi-line string", position);
		for (_ in 3...count)
			output.appendChar(quote);
		position += count;
		return output.toString();
	}

	function skipFirstNewline():Void {
		if (at(position) == "\n".code)
			position++;
		else if (at(position) == "\r".code && at(position + 1) == "\n".code)
			position += 2;
	}

	function multiLineCharacter(code:Int):Void {
		if (code == "\r".code) {
			if (at(position + 1) != "\n".code)
				throw error("a carriage return must be followed by a line feed", position);
			position += 2;
		} else {
			if (code != "\n".code)
				checkCharacter(code);
			position++;
		}
	}

	/** A backslash ending a line in a multi-line basic string drops it and the whitespace and line breaks after it. */
	function lineEndingBackslash():Bool {
		var scan = position + 1;
		while (at(scan) == " ".code || at(scan) == "\t".code)
			scan++;
		if (at(scan) != "\n".code && !(at(scan) == "\r".code && at(scan + 1) == "\n".code))
			return false;
		position = scan;
		while (true) {
			var code = at(position);
			if (code == " ".code || code == "\t".code || code == "\n".code)
				position++;
			else if (code == "\r".code && at(position + 1) == "\n".code)
				position += 2;
			else
				return true;
		}
	}

	function escape(output:StringBuilder):Void {
		var start = position;
		position++;
		var code = at(position++);
		switch code {
			case "b".code: output.appendChar(8);
			case "t".code: output.appendChar(9);
			case "n".code: output.appendChar(10);
			case "f".code: output.appendChar(12);
			case "r".code: output.appendChar(13);
			case '"'.code: output.appendChar(34);
			case "\\".code: output.appendChar(92);
			case "u".code: output.appendChar(unicode(4, start));
			case "U".code: output.appendChar(unicode(8, start));
			case _: throw error("unknown escape sequence", start);
		}
	}

	function unicode(digits:Int, start:Int):Int {
		var value = 0;
		for (_ in 0...digits) {
			var digit = hexDigit(at(position));
			if (digit < 0)
				throw error('\\${digits == 4 ? "u" : "U"} needs $digits hexadecimal digits', start);
			if (value > 0x10FFFF)
				throw error("escaped code point is above U+10FFFF", start);
			value = value * 16 + digit;
			position++;
		}
		if (value > 0x10FFFF || value >= 0xD800 && value <= 0xDFFF)
			throw error("escape is not a Unicode scalar value", start);
		return value;
	}

	function checkCharacter(code:Int):Void {
		if (code < 0x20 && code != "\t".code || code == 0x7F)
			throw error("control characters must be escaped", position);
	}

	/** An integer or a float: the token up to the next delimiter, checked against TOML's grammar. */
	function number():TomlValue {
		var start = position;
		while (position < length && !isDelimiter(at(position)))
			position++;
		if (position == start)
			throw error("expected a value", start);
		var token = Storage.slice(text, start, position);
		var sign = token.startsWith("+") || token.startsWith("-") ? 1 : 0,
			negative = token.startsWith("-"),
			body = Storage.slice(token, sign, Storage.end(token));
		if (body == "inf")
			return Float(negative ? Math.NEGATIVE_INFINITY : Math.POSITIVE_INFINITY);
		if (body == "nan")
			return Float(Math.NaN);
		if (sign == 0 && Storage.end(body) > 2 && body.startsWith("0")) {
			var prefix = Storage.byteAt(body, 1);
			var base = prefix == "x".code ? 16 : prefix == "o".code ? 8 : prefix == "b".code ? 2 : 0;
			if (base != 0)
				return Integer(radixInteger(Storage.slice(body, 2, Storage.end(body)), base, start));
		}
		var bodyLength = Storage.end(body);
		if (bodyLength == 0 || !isDigit(Storage.byteAt(body, 0)))
			throw error('invalid value "$token"', start);
		var digits = StringBuilder();
		if (negative)
			digits.appendChar("-".code);
		var index = digitRun(body, 0, digits, "integer part", start), decimal = false;
		if (Storage.byteAt(body, 0) == "0".code && index > 1)
			throw error("invalid number: leading zeros are not allowed", start);
		if (index < bodyLength && Storage.byteAt(body, index) == ".".code) {
			decimal = true;
			digits.appendChar(".".code);
			index = digitRun(body, index + 1, digits, "fraction", start);
		}
		if (index < bodyLength
			&& (Storage.byteAt(body, index) == "e".code || Storage.byteAt(body, index) == "E".code)) {
			decimal = true;
			digits.appendChar("e".code);
			index++;
			if (index < bodyLength
				&& (Storage.byteAt(body, index) == "+".code || Storage.byteAt(body, index) == "-".code)) {
				digits.appendChar(Storage.byteAt(body, index));
				index++;
			}
			index = digitRun(body, index, digits, "exponent", start);
		}
		if (index != bodyLength)
			throw error('invalid value "$token"', start);
		var cleaned = digits.toString();
		if (decimal)
			return switch Float.parse(cleaned) {
				case Ok(value): Float(value);
				case Err(_): throw error('invalid value "$token"', start);
			}
		return switch Int64.parse(cleaned) {
			case Ok(value): Integer(value);
			case Err(_): throw error("integer does not fit in 64 bits", start);
		}
	}

	/** Digits from `index` of `body`, with single underscores between them, appended to `output`; the index after them. */
	function digitRun(body:String, index:Int, output:StringBuilder, what:String, start:Int):Int {
		var first = index, end = Storage.end(body);
		while (index < end) {
			var code = Storage.byteAt(body, index);
			if (isDigit(code)) {
				output.appendChar(code);
				index++;
			} else if (code == "_".code && index > first && index + 1 < end && isDigit(Storage.byteAt(body, index + 1)))
				index++;
			else
				break;
		}
		if (index == first)
			throw error('invalid number: expected digits in the $what', start);
		return index;
	}

	function radixInteger(body:String, base:Int, start:Int):Int64 {
		var digits = StringBuilder(), previousDigit = false, end = Storage.end(body);
		for (index in 0...end) {
			var code = Storage.byteAt(body, index);
			if (code == "_".code && previousDigit && index + 1 < end) {
				previousDigit = false;
				continue;
			}
			var digit = hexDigit(code);
			if (digit < 0 || digit >= base)
				throw error('invalid digit in a base-$base integer', start);
			digits.appendChar(code);
			previousDigit = true;
		}
		if (!previousDigit)
			throw error("invalid number: expected digits", start);
		return switch Int64.parse(digits.toString(), base) {
			case Ok(value): value;
			case Err(_): throw error("integer does not fit in 64 bits", start);
		}
	}

	/** `1979-05-27`, `1979-05-27T07:32:00.5-07:00` (`t` or a space may separate), or `07:32:00`. */
	function dateTime():TomlDateTime {
		var start = position, kind:TomlDateTimeKind;
		if (at(position + 2) == ":".code) {
			time(start);
			kind = LocalTime;
		} else {
			date(start);
			var separator = at(position);
			if ((separator == "T".code || separator == "t".code || separator == " ".code) && isDigit(at(position + 1))
				&& isDigit(at(position + 2)) && at(position + 3) == ":".code) {
				position++;
				time(start);
				kind = LocalDateTime;
				var code = at(position);
				if (code == "Z".code || code == "z".code) {
					position++;
					kind = OffsetDateTime;
				} else if (code == "+".code || code == "-".code) {
					position++;
					if (twoDigits(start) > 23 || at(position++) != ":".code || twoDigits(start) > 59)
						throw error("invalid time offset", start);
					kind = OffsetDateTime;
				}
			} else
				kind = LocalDate;
		}
		if (position < length && !isDelimiter(at(position)))
			throw error("invalid date or time", start);
		return TomlDateTime(kind, Storage.slice(text, start, position));
	}

	function date(start:Int):Void {
		var year = twoDigits(start) * 100 + twoDigits(start);
		if (at(position++) != "-".code)
			throw error("invalid date", start);
		var month = twoDigits(start);
		if (at(position++) != "-".code)
			throw error("invalid date", start);
		var day = twoDigits(start);
		var leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0),
			days = month == 2 ? (leap ? 29 : 28) : month == 4 || month == 6 || month == 9 || month == 11 ? 30 : 31;
		if (month < 1 || month > 12 || day < 1 || day > days)
			throw error("invalid date", start);
	}

	function time(start:Int):Void {
		var hour = twoDigits(start);
		if (at(position++) != ":".code)
			throw error("invalid time", start);
		var minute = twoDigits(start);
		if (at(position++) != ":".code)
			throw error("invalid time: seconds are required", start);
		var second = twoDigits(start);
		if (hour > 23 || minute > 59 || second > 60)
			throw error("invalid time", start);
		if (at(position) == ".".code) {
			position++;
			if (!isDigit(at(position)))
				throw error("invalid time: expected digits after the decimal point", start);
			while (isDigit(at(position)))
				position++;
		}
	}

	function twoDigits(start:Int):Int {
		var high = at(position), low = at(position + 1);
		if (!isDigit(high) || !isDigit(low))
			throw error("invalid date or time", start);
		position += 2;
		return (high - "0".code) * 10 + low - "0".code;
	}

	/** Spaces and tabs. */
	function skipSpace():Void {
		while (position < length && (at(position) == " ".code || at(position) == "\t".code))
			position++;
	}

	/** Whitespace, line breaks and comments, as between an array's values. */
	function skipBlank():Void {
		while (true) {
			skipSpace();
			var code = at(position);
			if (code == "#".code)
				comment();
			else if (code == "\n".code || code == "\r".code)
				newline();
			else
				return;
		}
	}

	/** After a key/value pair or a header: an optional comment, then a line break or the end. */
	function endLine():Void {
		skipSpace();
		if (at(position) == "#".code)
			comment();
		if (position >= length)
			return;
		var code = at(position);
		if (code != "\n".code && code != "\r".code)
			throw error("expected the end of the line", position);
		newline();
	}

	function comment():Void {
		position++;
		while (position < length && at(position) != "\n".code && at(position) != "\r".code) {
			checkCharacter(at(position));
			position++;
		}
	}

	function newline():Void {
		if (at(position) == "\r".code) {
			if (at(position + 1) != "\n".code)
				throw error("a carriage return must be followed by a line feed", position);
			position++;
		}
		position++;
	}

	function expect(code:Int, message:String):Void {
		if (at(position) != code)
			throw error(message, position);
		position++;
	}

	function startsWith(literal:String):Bool {
		var literalLength = Storage.end(literal);
		return position + literalLength <= length && Storage.matchesAt(text, literal, position, literalLength);
	}

	/** The byte at `offset`, or -1 past the end. */
	inline function at(offset:Int):Int
		return offset < length ? Storage.byteAt(text, offset) : -1;

	/** The failure `reason` at the byte `offset`, with its line and column. */
	function error(reason:String, offset:Int):TomlFailure {
		var line = 1, lineStart = 0, end = offset < length ? offset : length;
		for (index in 0...end)
			if (Storage.byteAt(text, index) == "\n".code) {
				line++;
				lineStart = index + 1;
			}
		var column = 1;
		for (index in lineStart...end)
			if (Storage.byteAt(text, index) & 0xC0 != 0x80)
				column++;
		return TomlFailure(TomlError(reason, line, column));
	}

	static function isBareKey(code:Int):Bool
		return code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code || isDigit(code)
			|| code == "_".code || code == "-".code;

	static inline function isDigit(code:Int):Bool
		return code >= "0".code && code <= "9".code;

	static function isDelimiter(code:Int):Bool
		return code == " ".code || code == "\t".code || code == "\n".code || code == "\r".code || code == ",".code
			|| code == "]".code || code == "}".code || code == "#".code || code < 0;

	static function hexDigit(code:Int):Int {
		if (isDigit(code))
			return code - "0".code;
		if (code >= "a".code && code <= "f".code)
			return code - "a".code + 10;
		if (code >= "A".code && code <= "F".code)
			return code - "A".code + 10;
		return -1;
	}
}

/** A document that is not TOML, carried out of the recursion to `parse`. */
private class TomlFailure extends Exception {

	public function new(public final error:TomlError) {
		super(error.toString());
	}
}

/** How a table came to be, which decides what may add to it later. */
private enum TableOrigin {
	/** Made on the way to a header's table (`a` for `[a.b]`); a later `[a]` may still define it. */
	Implicit;

	/** By a header, or the document itself. */
	Defined;

	/** By a dotted key (`a.b = 1` makes `a`); more dotted keys may add to it, a header may not define it. */
	Dotted;

	/** An inline table: nothing adds to it. */
	Frozen;
}

/** What a key holds while the document is read. */
private enum Entry {
	/** A finished value. */
	Value(value:TomlValue);

	/** A table that later lines may still add to. */
	Child(table:OpenTable);

	/** An array of tables, whose last item later lines may add to. */
	Tables(tables:Array<OpenTable>);
}

/** A table while the document is read, which knows its keys' order and origin; `toTable` makes the `TomlTable`. */
private class OpenTable {
	public var origin:TableOrigin;
	public final names:Array<String> = [];
	public final entries = Map<String, Entry>();

	public function new(origin:TableOrigin)
		this.origin = origin;

	public function add(name:String, entry:Entry):Void {
		names.push(name);
		entries.set(name, entry);
	}

	public function freeze():Void {
		origin = Frozen;
		for (entry in entries)
			if (entry is Child(table)) {
				table.freeze();
			}
	}

	public function toTable():TomlTable {
		var fields:Array<TomlField> = [];
		for (name in names) {
			var value:TomlValue = switch entries.get(name) {
				case Value(value): value;
				case Child(table): Table(table.toTable());
				case Tables(tables): Array([for (table in tables) TomlValue.Table(table.toTable())]);
				case null: throw Exception('the TOML key "$name" has no entry');
			}
			fields.push(TomlField(name, value));
		}
		return TomlTable.ofDistinct(fields);
	}
}

/** Writes tables and values as TOML text. */
private class TomlWriter {
	final output = StringBuilder();

	public function new() {}

	public function toString():String
		return output.toString();

	/** The fields of `table` that print as `key = value` lines, then the sections under `path`. */
	public function document(table:TomlTable, path:Array<String>, root:Bool):Void {
		var sections:Array<TomlField> = [];
		for (field in table) {
			switch field.value {
				case Table(child) if (root || holdsTable(child)):
					sections.push(field);
					continue;
				case _:
			}
			key(field.name);
			output.append(" = ");
			write(field.value);
			output.appendChar("\n".code);
		}
		for (section in sections) {
			var sectionPath = path.concat([section.name]);
			if (output.byteLength() > 0)
				output.appendChar("\n".code);
			output.appendChar("[".code);
			for (index in 0...sectionPath.length) {
				if (index > 0)
					output.appendChar(".".code);
				key(sectionPath[index]);
			}
			output.append("]\n");
			if (section.value is Table(child)) {
				document(child, sectionPath, false);
			}
		}
	}

	public function write(value:TomlValue):Void {
		switch value {
			case String(value):
				string(value);
			case Integer(value):
				output.append('$value');
			case Float(value):
				output.append(number(value));
			case Bool(value):
				output.append(value ? "true" : "false");
			case DateTime(value):
				output.append(value.text);
			case Array(items):
				output.appendChar("[".code);
				for (index in 0...items.length) {
					if (index > 0)
						output.append(", ");
					write(items[index]);
				}
				output.appendChar("]".code);
			case Table(fields):
				output.appendChar("{".code);
				var first = true;
				for (field in fields) {
					output.append(first ? " " : ", ");
					first = false;
					key(field.name);
					output.append(" = ");
					write(field.value);
				}
				output.append(first ? "}" : " }");
		}
	}

	static function number(value:Float):String {
		if (value.isNaN())
			return "nan";
		if (!value.isFinite())
			return value > 0 ? "inf" : "-inf";
		var text = '$value';
		return text.find(".") != null || text.find("e") != null || text.find("E") != null ? text : text + ".0";
	}

	function string(value:String):Void {
		output.appendChar('"'.code);
		var end = Storage.end(value), run = 0;
		for (index in 0...end) {
			var code = Storage.byteAt(value, index);
			var escaped:Null<String> = switch code {
				case '"'.code: '\\"';
				case "\\".code: "\\\\";
				case "\n".code: "\\n";
				case "\r".code: "\\r";
				case "\t".code: "\\t";
				case 8: "\\b";
				case 12: "\\f";
				case _ if (code < 0x20 || code == 0x7F): "\\u00" + hexDigit(code >> 4) + hexDigit(code & 15);
				case _: null;
			}
			if (escaped != null) {
				if (index > run)
					output.append(Storage.slice(value, run, index));
				output.append(escaped);
				run = index + 1;
			}
		}
		if (run < end)
			output.append(run == 0 ? value : Storage.slice(value, run, end));
		output.appendChar('"'.code);
	}

	/** `name` bare when TOML allows it, quoted otherwise. */
	public function key(name:String):Void {
		var end = Storage.end(name);
		var bare = end > 0;
		for (index in 0...end) {
			var code = Storage.byteAt(name, index);
			if (!(code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code
				|| code >= "0".code && code <= "9".code || code == "_".code || code == "-".code)) {
				bare = false;
				break;
			}
		}
		if (bare)
			output.append(name);
		else
			string(name);
	}

	static function holdsTable(table:TomlTable):Bool {
		for (field in table)
			if (field.value.match(Table(_)))
				return true;
		return false;
	}

	static function hexDigit(value:Int):String
		return String.fromCharCode(value < 10 ? 48 + value : 55 + value);
}
