package std.hxon;

import std.bytes.Bytes;
import std.hxon.HxonDialect;
import std.hxon.HxonSpan;

/**
 * The lexer and grammar of HXON, over the UTF-8 bytes of one file. It builds nothing itself: a subclass makes its own nodes,
 * with `B` for an open block and `E` for an expression, from the calls the reader makes in source order, and reports errors in
 * its own way. Offsets are byte offsets, and every range is half-open.
 *
 * Trivia belongs to the surrounding document: a range ends at the last byte of its last token, before any space or comment.
 */
abstract class HxonReader<B, E> {
	static inline final ID_RULE = 'use letters, digits, "-" and "_", starting with a letter or digit';

	/** How many blocks, or expressions, may be inside one another. */
	static inline final MAX_DEPTH = 64;

	static inline final COMPARISON = 3;

	/** Tighter than any binary operator: what a prefix operator applies to. */
	static inline final UNARY = 6;

	final bytes:Bytes;
	final dialect:HxonDialect;

	/** The byte at the cursor. */
	var pos = 0;

	/** The end of the last token. */
	var last = 0;

	/** Comments skipped so far: a header or key without any can be written out again from its tokens. */
	var comments = 0;

	function new(bytes:Bytes, dialect:HxonDialect) {
		this.bytes = bytes;
		this.dialect = dialect;
	}

	/** Whether `text` is a name: what a block kind, a field, a `let` or a record key is written as. */
	public static function identifier(text:String):Bool {
		final data = Bytes.ofString(text);
		if (data.length == 0 || !letter(data.get(0)))
			return false;
		for (i in 1...data.length)
			if (!digit(data.get(i)) && !letter(data.get(i)))
				return false;
		return true;
	}

	/** Whether `text` can be written after `#` as a block ID. */
	public static function blockId(text:String):Bool {
		final data = Bytes.ofString(text);
		if (data.length == 0 || data.get(0) == "-".code || data.get(0) == "_".code)
			return false;
		for (i in 0...data.length)
			if (!idCharacter(data.get(i)))
				return false;
		return true;
	}

	// ---- what a subclass builds ----

	/** Throws the error `message`, about the bytes from `start` to `end`. */
	@:noReturn abstract function raise(message:String, start:Int, end:Int):Void;

	/** The string the JSON string literal `raw`, quotes included, spells, or null when it is not one. */
	abstract function decodeString(raw:String):Null<String>;

	/**
	 * A block of `owner`, or of the file for a null one, from its header; `enterBlock` follows once its "{" is found. A
	 * `defaults` block has no labels and no ID. Label spans are collected for the `Document` dialect only.
	 */
	abstract function openBlock(owner:Null<B>, start:Int, kind:String, labels:Array<String>, labelSpans:Array<HxonSpan>,
			id:Null<String>, idSpan:Null<HxonSpan>):B;

	/** The "{" of `block` is at `open` and its header ends at `headerEnd`; `plain` when no comment lies inside the header. */
	function enterBlock(block:B, headerEnd:Int, open:Int, plain:Bool):Void {}

	/** `block` is complete, and ends after its "}" at `end`. */
	abstract function closeBlock(owner:Null<B>, block:B, end:Int):Void;

	/** How messages name `block`: its kind with its first label, or else its ID. */
	abstract function blockTitle(block:B):String;

	/** The ID just read at the header of a block, from the `#` at `start`: the place to refuse a repeated one. */
	function declareId(id:String, start:Int):Void {}

	abstract function hasField(owner:B, name:String):Bool;

	/** `name = value`, the value from `start` to `end`; `plain` when no comment lies between the name and the value. */
	abstract function assign(owner:B, keyStart:Int, name:String, value:E, start:Int, end:Int, plain:Bool):Void;

	/** Whether `owner`, or the file for a null one, already binds `name` with `let`. */
	abstract function hasLet(owner:Null<B>, name:String):Bool;

	/** `let name = value`, `let` at `letStart` and the name at `nameStart`. */
	abstract function bindLet(owner:Null<B>, letStart:Int, nameStart:Int, name:String, value:E, start:Int, end:Int,
			plain:Bool):Void;

	/** The value of a field of `owner`, or of the `let` called `letName`, is read next. */
	function beginValue(owner:Null<B>, letName:Null<String>):Void {}

	/** `import "target"` from `start`, the quoted path from `targetStart` to `end`. */
	abstract function include(owner:Null<B>, target:String, start:Int, targetStart:Int, end:Int, plain:Bool):Void;

	/** Whether `owner` already has a `defaults` block for `kind`. The `Document` dialect alone reads them. */
	function hasDefaults(owner:Null<B>, kind:String):Bool
		return false;

	/** The `defaults` block `rule`, which `openBlock` made, is complete. */
	function closeDefaults(owner:Null<B>, rule:B, end:Int):Void {}

	/** A number as written, and its unit suffix, empty for none. */
	abstract function decimal(spelling:String, suffix:String, start:Int, end:Int):E;

	/** The suffix of a number, read from `unitStart`; the `Embedded` dialect may read more of it. */
	function quantitySuffix(unitStart:Int, suffix:String):String
		return suffix;

	abstract function text(value:String, start:Int, end:Int):E;

	abstract function boolean(value:Bool, start:Int, end:Int):E;

	abstract function nil(start:Int, end:Int):E;

	/** A name, or names joined by `.`, with the range of each part for the `Document` dialect. */
	abstract function path(parts:Array<String>, spans:Array<HxonSpan>, start:Int, end:Int):E;

	/** The `#id` token of a reference, whether or not a `.field` path follows. */
	function blockReference(id:String, start:Int, end:Int):Void {}

	abstract function reference(id:String, start:Int, end:Int):E;

	/** `#id.field`, which the `Document` dialect alone reads. */
	function referencePath(id:String, parts:Array<String>, start:Int, end:Int):E
		fail("A reference cannot have a path here", start, end);

	/** An expression in parentheses, which span `start` to `end`. */
	function grouped(value:E, start:Int, end:Int):E
		return value;

	abstract function list(values:Array<E>, start:Int, end:Int):E;

	/** A record: its keys in order, where each is written, and their values. */
	abstract function record(keys:Array<String>, keyStarts:Array<Int>, values:Array<E>, start:Int, end:Int):E;

	abstract function call(name:String, arguments:Array<E>, start:Int, end:Int):E;

	abstract function negative(operand:E, start:Int, end:Int):E;

	abstract function not(operand:E, start:Int, end:Int):E;

	abstract function binary(op:String, left:E, right:E, start:Int, end:Int):E;

	abstract function conditional(condition:E, then:E, otherwise:E, start:Int, end:Int):E;

	/** A comma before the bracket that closes a list or record: the offsets of both brackets and the comma. */
	function trailingComma(open:Int, comma:Int, close:Int):Void {}

	// ---- the cursor ----

	/** Report the token at the cursor, or the given range. */
	@:noReturn function fail(message:String, ?start:Int, ?end:Int):Void {
		final from = start ?? pos;
		raise(message, from, end ?? tokenEnd(from));
	}

	inline function at(i:Int):Int
		return i < bytes.length ? bytes.get(i) : -1;

	inline function peek():Int
		return at(pos);

	inline function slice(start:Int, end:Int):String
		return bytes.getString(start, end - start);

	static inline function digit(c:Int):Bool
		return c >= 48 && c <= 57;

	static inline function letter(c:Int):Bool
		return c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

	static function idCharacter(c:Int):Bool
		return digit(c) || letter(c) || c == "-".code;

	/** Past the word at `start`, or the one character of any other token, whole in UTF-8. */
	function tokenEnd(start:Int):Int {
		var end = start;
		if (letter(at(end)) || digit(at(end))) {
			while (letter(at(end)) || digit(at(end)))
				end++;
			return end;
		}
		if (end < bytes.length)
			end++;
		while ((at(end) & 192) == 128 && end < bytes.length)
			end++;
		return end;
	}

	/** What is at the cursor, for messages. */
	function found():String {
		if (peek() < 0)
			return "the end of the source";
		return peek() == 34 ? "a string" : '"' + slice(pos, tokenEnd(pos)) + '"';
	}

	/** Move past spaces and comments. */
	function skip():Void {
		last = pos;
		while (true) {
			final c = peek();
			if (c == 32 || c == 9 || c == 10 || c == 13)
				pos++;
			else if (c == "/".code && at(pos + 1) == "/".code) {
				while (peek() >= 0 && peek() != 10 && peek() != 13)
					pos++;
				comments++;
			} else if (c == "/".code && at(pos + 1) == "*".code) {
				final start = pos;
				pos += 2;
				while (peek() != "*".code || at(pos + 1) != "/".code) {
					if (peek() < 0)
						fail('Unclosed comment: missing "*/"', start, start + 2);
					pos++;
				}
				pos += 2;
				comments++;
			} else
				break;
		}
	}

	function take(c:Int):Bool {
		if (peek() != c)
			return false;
		pos++;
		skip();
		return true;
	}

	function require(token:Int):Void {
		if (!take(token))
			fail('Expected "${String.fromCharCode(token)}", found ${found()}');
	}

	function name():String {
		if (!letter(peek()))
			fail('Expected a name, found ${found()}');
		final start = pos;
		while (letter(peek()) || digit(peek()))
			pos++;
		final value = slice(start, pos);
		skip();
		return value;
	}

	function quoted():String {
		final start = pos++;
		while (peek() != 34) {
			if (peek() == 92)
				pos++;
			if (peek() < 0)
				fail("Unclosed string: missing \"", start, start + 1);
			pos++;
		}
		pos++;
		final value = decodeString(slice(start, pos));
		if (value == null)
			fail("Invalid string: check its escapes", start, pos);
		skip();
		return value;
	}

	/** Whether an ID may end here: at a space, a comment, a bracket, a comma, a string, or `.` in an expression. */
	function idBoundary(allowMember:Bool):Bool {
		final c = peek();
		if (allowMember && c == ".".code)
			return true;
		if (c == "/".code)
			return at(pos + 1) == "/".code || at(pos + 1) == "*".code;
		return c <= 32 || c == 34 || c == "{".code || c == "}".code || c == "[".code || c == "]".code || c == "(".code
			|| c == ")".code || c == ",".code;
	}

	/** An ID after `#`, in a block's header or as a value. */
	function identity(allowMember:Bool):String {
		final hash = pos++;
		final start = pos;
		if (digit(peek()) || (letter(peek()) && peek() != "_".code))
			while (idCharacter(peek()))
				pos++;
		if (pos == start || !idBoundary(allowMember)) {
			if (idBoundary(allowMember))
				fail('Empty block ID: write its name after "#", as in #north-wall', hash, start);
			final wrong = slice(pos, idCharacter(peek()) ? pos + 1 : tokenEnd(pos));
			while (!idBoundary(allowMember))
				pos++;
			fail('Invalid block ID "${slice(hash, pos)}": "$wrong" is not allowed there; $ID_RULE', hash, pos);
		}
		final id = slice(start, pos);
		skip();
		return id;
	}

	// ---- blocks ----

	/** One field, nested block or directive of `owner`, or of the file outside any block. */
	function item(owner:Null<B>, depth:Int):Void {
		if (!letter(peek()))
			unexpected(owner);
		final start = pos;
		final before = comments;
		final key = name();
		if (key == "defaults" && letter(peek())) {
			if (dialect != Document)
				fail(dialect == Schema ? "A schema cannot hold a defaults block: give the field a default"
					: "Embedded HXON cannot hold a defaults block: give the struct's field a default", start);
			defaultsBlock(owner, start, before);
			return;
		}
		if (key == "let" && letter(peek())) {
			letBinding(owner, start, before);
			return;
		}
		final labels:Array<String> = [];
		final spans:Array<HxonSpan> = [];
		var target = pos;
		while (peek() == 34) {
			final from = pos;
			labels.push(quoted());
			if (dialect == Document)
				spans.push({start: from, end: last});
		}
		// `import "x" { ... }` stays a block of that kind.
		if (key == "import" && labels.length == 1 && peek() != "{".code && peek() != "#".code) {
			if (dialect == Schema)
				fail("A schema is one file and cannot import", start);
			include(owner, labels[0], start, target, last, comments == before);
			return;
		}
		if (labels.length == 0 && peek() == "=".code) {
			if (owner == null)
				fail('Field "$key" is outside any block: move it inside the braces of one', start);
			assignment(owner, key, start, before);
			return;
		}
		block(owner, start, before, key, labels, spans, depth);
	}

	@:noReturn function unexpected(owner:Null<B>):Void {
		final c = peek();
		if (owner == null) {
			if (c == "}".code)
				fail('Unmatched "}": no block is open here');
			fail('Expected a block, found ${found()}');
		}
		if (c == ",".code || c == ";".code)
			fail('Unexpected ${found()}: a space or line break separates fields');
		if (c == 34 || c == "#".code)
			fail('Expected a block kind or field name before ${found()} in ${blockTitle(owner)}');
		fail('Expected a field, a nested block or "}" in ${blockTitle(owner)}, found ${found()}');
	}

	/** `= value` of a field, from the "=". */
	function assignment(owner:B, key:String, keyStart:Int, before:Int):Void {
		if (hasField(owner, key))
			fail('Duplicate field "$key" in ${blockTitle(owner)}', keyStart);
		require("=".code);
		final plain = comments == before;
		if (peek() < 0 || peek() == "}".code)
			fail('Field "$key" has no value: found ${found()} after "="');
		final start = pos;
		beginValue(owner, null);
		final value = expression(0, 0);
		if (pos == last && letter(peek()))
			fail('Expected a space or line break after the value of "$key"');
		assign(owner, keyStart, key, value, start, last, plain);
	}

	/** `let name = expr`, from the binding name. */
	function letBinding(owner:Null<B>, letStart:Int, before:Int):Void {
		if (dialect == Schema)
			fail("A schema cannot hold a let binding", letStart);
		final nameStart = pos;
		final bindingName = name();
		if (hasLet(owner, bindingName))
			fail('Duplicate let "$bindingName" here', nameStart);
		if (peek() != "=".code)
			fail('Expected "=" after "let $bindingName", found ${found()}');
		require("=".code);
		final plain = comments == before;
		if (peek() < 0 || peek() == "}".code)
			fail('Let "$bindingName" has no value: found ${found()} after "="');
		final start = pos;
		beginValue(owner, bindingName);
		final value = expression(0, 0);
		if (pos == last && letter(peek()))
			fail('Expected a space or line break after the value of "let $bindingName"');
		bindLet(owner, letStart, nameStart, bindingName, value, start, last, plain);
	}

	/** `defaults KIND { field = value ... }`, from the kind. */
	function defaultsBlock(owner:Null<B>, start:Int, before:Int):Void {
		final kindStart = pos;
		final kind = name();
		if (hasDefaults(owner, kind))
			fail('Duplicate defaults for "$kind" here: merge the two', kindStart);
		final rule = openBlock(owner, start, kind, [], [], null, null);
		final title = 'defaults $kind';
		final open = enter(rule, before, title);
		while (!close(open, title)) {
			final from = pos;
			if (!letter(peek()))
				unexpected(rule);
			final mark = comments;
			final key = name();
			if (peek() != "=".code)
				fail('defaults $kind can only hold fields: expected "=" after "$key"', from);
			assignment(rule, key, from, mark);
		}
		closeDefaults(owner, rule, last);
	}

	function block(owner:Null<B>, start:Int, before:Int, kind:String, labels:Array<String>, spans:Array<HxonSpan>,
			depth:Int):Void {
		if (depth >= MAX_DEPTH)
			fail("Block nesting limit", start);
		var id:Null<String> = null;
		var idSpan:Null<HxonSpan> = null;
		if (peek() == "#".code) {
			final hash = pos;
			id = identity(false);
			idSpan = {start: hash, end: last};
			declareId(id, hash);
			if (peek() == 34)
				fail('Labels come before the ID: move this one ahead of "#$id"');
			if (peek() == "#".code)
				fail('Block already has the ID "#$id"');
		}
		final node = openBlock(owner, start, kind, labels, spans, id, idSpan);
		if (labels.length == 0 && id == null && peek() != "{".code)
			fail('Expected "=" or "{" after "$kind", found ${found()}');
		final open = enter(node, before, blockTitle(node));
		while (!close(open, blockTitle(node)))
			item(node, depth + 1);
		closeBlock(owner, node, last);
	}

	/** Takes the "{" of `node`, and returns where it is. */
	function enter(node:B, before:Int, title:String):Int {
		if (peek() != "{".code)
			fail('Expected "{" to open $title, found ${found()}');
		final open = pos;
		enterBlock(node, last, open, comments == before);
		take("{".code);
		return open;
	}

	/** Takes the "}" of the block opened at `open` when it is next. */
	function close(open:Int, title:String):Bool {
		if (peek() < 0)
			fail('Unclosed $title: missing the "}" for this "{"', open, open + 1);
		return take("}".code);
	}

	// ---- expressions ----

	/** The binary operator at the cursor, or an empty string. */
	function binaryOperator():String {
		final c = peek();
		final next = at(pos + 1);
		if (c == "i".code && next == "n".code && !letter(at(pos + 2)) && !digit(at(pos + 2))) {
			// `in` is not reserved: do not consume a following `in = ...` field or `in { ... }` block.
			final saved = pos;
			final savedLast = last;
			final savedComments = comments;
			pos += 2;
			skip();
			final following = peek();
			final nextFollowing = at(pos + 1);
			pos = saved;
			last = savedLast;
			comments = savedComments;
			if ((following == "=".code && nextFollowing != "=".code) || following == "{".code)
				return "";
			return "in";
		}
		return switch c {
			case "+".code, "-".code, "*".code, "/".code: String.fromCharCode(c);
			case "<".code, ">".code: String.fromCharCode(c) + (next == "=".code ? "=" : "");
			case "=".code, "!".code if (next == "=".code): String.fromCharCode(c) + "=";
			case "&".code, "|".code if (next == c): c == "&".code ? "&&" : "||";
			default: "";
		};
	}

	static function precedence(op:String):Int
		return switch op {
			case "||": 1;
			case "&&": 2;
			case "==", "!=", "<", "<=", ">", ">=", "in": COMPARISON;
			case "+", "-": 4;
			case "*", "/": 5;
			default: 0;
		};

	/** The expression at the cursor, of operators binding tighter than `minimum`. */
	function expression(minimum:Int, depth:Int):E {
		if (depth >= MAX_DEPTH)
			fail("Expression nesting limit");
		final start = pos;
		var left = primary(depth);
		var compared = false;
		while (true) {
			final op = binaryOperator();
			final p = precedence(op);
			if (p <= minimum) {
				if (minimum > 0 || dialect != Embedded || !take("?".code))
					return left;
				final then = expression(0, depth + 1);
				require(":".code);
				final otherwise = expression(0, depth + 1);
				return conditional(left, then, otherwise, start, last);
			}
			if (p == COMPARISON) {
				// `a < b < c` would compare a boolean with c.
				if (compared)
					fail('Comparisons do not chain: join two with "&&"', pos, pos + op.byteLength());
				compared = true;
			}
			pos += op.byteLength();
			skip();
			final right = expression(p, depth + 1);
			left = binary(op, left, right, start, last);
		}
	}

	/** Whether another element follows in the brackets opened at `open`. The comma after the last one is optional. */
	function another(open:Int, closing:Int):Bool {
		final comma = pos;
		if (!take(",".code))
			return false;
		if (peek() != closing)
			return true;
		trailingComma(open, comma, pos);
		return false;
	}

	function closing(token:Int):Void {
		if (!take(token))
			fail('Expected "," or "${String.fromCharCode(token)}", found ${found()}');
	}

	/** The arguments of a call, after its "(". */
	function callArguments(depth:Int):Array<E> {
		final values:Array<E> = [];
		if (!take(")".code)) {
			do {
				values.push(expression(0, depth + 1));
			} while (take(",".code));
			closing(")".code);
		}
		return values;
	}

	/** The rest of `if (condition) value else value`, from the "(". */
	function ifExpression(start:Int, depth:Int):E {
		take("(".code);
		final condition = expression(0, depth + 1);
		require(")".code);
		final then = expression(0, depth + 1);
		final from = pos;
		if (!letter(peek()) || name() != "else")
			fail('Expected "else" after the first value of an "if"', from);
		final otherwise = expression(0, depth + 1);
		return conditional(condition, then, otherwise, start, last);
	}

	function primary(depth:Int):E {
		final start = pos;
		if (peek() == 34) {
			final value = quoted();
			return text(value, start, last);
		}
		if (peek() == "#".code) {
			final id = identity(dialect == Document);
			blockReference(id, start, last);
			if (dialect == Document && take(".".code)) {
				final parts = [name()];
				while (take(".".code))
					parts.push(name());
				return referencePath(id, parts, start, last);
			}
			return reference(id, start, last);
		}
		if (take("-".code)) {
			final operand = expression(UNARY, depth + 1);
			return negative(operand, start, last);
		}
		if (take("!".code)) {
			final operand = expression(UNARY, depth + 1);
			return not(operand, start, last);
		}
		if (take("(".code)) {
			final value = expression(0, depth + 1);
			require(")".code);
			return grouped(value, start, last);
		}
		if (take("[".code)) {
			final values:Array<E> = [];
			if (!take("]".code)) {
				do {
					values.push(expression(0, depth + 1));
				} while (another(start, "]".code));
				closing("]".code);
			}
			return list(values, start, last);
		}
		if (take("{".code)) {
			final keys:Array<String> = [];
			final keyStarts:Array<Int> = [];
			final values:Array<E> = [];
			final seen:Map<String, Bool> = [];
			if (!take("}".code)) {
				do {
					final from = pos;
					final key = name();
					if (seen.exists(key))
						fail('Duplicate record key "$key"', from);
					seen.set(key, true);
					require("=".code);
					keys.push(key);
					keyStarts.push(from);
					values.push(expression(0, depth + 1));
				} while (another(start, "}".code));
				closing("}".code);
			}
			return record(keys, keyStarts, values, start, last);
		}
		if (digit(peek()))
			return number(start);
		if (!letter(peek()))
			fail('Expected a value, found ${found()}');
		final key = name();
		return switch key {
			case "true": boolean(true, start, last);
			case "false": boolean(false, start, last);
			case "null": nil(start, last);
			// Not reserved otherwise: `if` alone and `if.x` are paths.
			case "if" if (peek() == "(".code): ifExpression(start, depth);
			default:
				if (take("(".code)) {
					final arguments = callArguments(depth);
					return call(key, arguments, start, last);
				}
				final parts = [key];
				final spans:Array<HxonSpan> = [];
				if (dialect == Document)
					spans.push({start: start, end: last});
				while (take(".".code)) {
					final from = pos;
					parts.push(name());
					if (dialect == Document)
						spans.push({start: from, end: last});
				}
				path(parts, spans, start, last);
		};
	}

	function number(start:Int):E {
		while (digit(peek()))
			pos++;
		if (peek() == ".".code) {
			pos++;
			if (!digit(peek()))
				fail("Expected decimal digits");
			while (digit(peek()))
				pos++;
		}
		// A numeric exponent must start with digits or a sign to distinguish suffixes like eV.
		if (peek() == "e".code || peek() == "E".code) {
			final following = at(pos + 1);
			if (digit(following) || following == "+".code || following == "-".code) {
				pos++;
				if (!digit(peek()))
					pos++;
				if (!digit(peek()))
					fail("Expected exponent digits");
				while (digit(peek()))
					pos++;
			}
		}
		final spelling = slice(start, pos);
		if (letter(peek())) {
			final unit = pos;
			final suffix = quantitySuffix(unit, name());
			return decimal(spelling, suffix, start, last);
		}
		skip();
		return decimal(spelling, "", start, last);
	}
}
