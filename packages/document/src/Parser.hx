package std.document;

import std.bytes.Bytes;
import std.document.Block.PathUse;
import std.document.Block.TokenSpan;
import std.expression.Expression;
import std.json.Json;

internal class ParseFailure extends Exception {
	public final problem:Problem;
	public function new(problem:Problem) {
		super(problem.message);
		this.problem = problem;
	}
}

internal class Parser {
	final bytes:Bytes;
	final source:String;
	final ids:Map<String, Block> = [];
	final fields:Map<Int, Field> = [];
	var pos = 0;
	var uses:Array<PathUse> = [];
	// Trivia belongs to the surrounding document, outside the value's range.
	var last = 0;

	public function new(source:String) {
		this.source = source;
		bytes = Bytes.ofString(source);
	}

	function fail(message:String):Void throw new ParseFailure(new Problem(pos, message));
	function at(i:Int):Int return i < bytes.length ? bytes.get(i) : -1;
	function peek():Int return at(pos);
	function slice(start:Int):String return bytes.getString(start, pos - start);
	static function digit(c:Int):Bool return c >= 48 && c <= 57;
	static function letter(c:Int):Bool return c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

	internal static function identifier(text:String):Bool {
		final data = Bytes.ofString(text);
		if (data.length == 0 || !letter(data.get(0))) return false;
		for (i in 1...data.length) if (!digit(data.get(i)) && !letter(data.get(i))) return false;
		return true;
	}

	function skip():Void {
		last = pos;
		while (true) {
			final c = peek();
			if (c == 32 || c == 9 || c == 10 || c == 13) pos++;
			else if (c == "/".code && at(pos + 1) == "/".code) {
				while (peek() >= 0 && peek() != 10 && peek() != 13) pos++;
			} else if (c == "/".code && at(pos + 1) == "*".code) {
				pos += 2;
				while (peek() != "*".code || at(pos + 1) != "/".code) {
					if (peek() < 0) fail("Unclosed comment");
					pos++;
				}
				pos += 2;
			} else break;
		}
	}

	function take(c:Int):Bool {
		if (peek() != c) return false;
		pos++;
		skip();
		return true;
	}
	function require(token:Int):Void {
		if (!take(token)) fail('Expected ${String.fromCharCode(token)}');
	}
	function name():String {
		if (!letter(peek())) fail("Expected identifier");
		final start = pos;
		while (letter(peek()) || digit(peek())) pos++;
		final value = slice(start);
		skip();
		return value;
	}
	function quoted():String {
		final start = pos++;
		while (peek() != 34) {
			if (peek() == 92) pos++;
			if (peek() < 0) fail("Unclosed string");
			pos++;
		}
		pos++;
		final text = switch Json.parse(slice(start)) {
			case Ok(Text(value)): value;
			default: throw new ParseFailure(new Problem(start, "Invalid string"));
		}
		skip();
		return text;
	}

	public function document():Document {
		final roots:Array<Block> = [];
		skip();
		do {
			final start = pos;
			roots.push(block(start, name(), 0));
		} while (peek() >= 0);
		return new Document(source, roots, ids, fields);
	}

	function block(offset:Int, kind:String, depth:Int):Block {
		if (depth >= 64) fail("Block nesting limit");
		final labels:Array<String> = [];
		final labelSpans:Array<TokenSpan> = [];
		while (peek() == 34) {
			final start = pos;
			labels.push(quoted());
			labelSpans.push({start: start, end: last});
		}
		var id:Null<String> = null;
		if (peek() == "#".code) {
			final start = ++pos;
			while (digit(peek()) || (peek() >= 97 && peek() <= 102)) pos++;
			if (pos == start || pos - start > 16) fail("Invalid block ID");
			id = slice(start);
			if (ids.exists(id)) fail("Duplicate block ID");
			skip();
		}
		final node = new Block(offset, kind, labels, id, labelSpans);
		if (id != null) ids.set(id, node);
		require("{".code);
		final seen:Map<String, Bool> = [];
		while (!take("}".code)) {
			final keyStart = pos;
			final key = name();
			if (take("=".code)) {
				if (seen.exists(key)) fail('Duplicate field $key');
				seen.set(key, true);
				final start = pos;
				uses = node.references;
				final value = expression(0, 0);
				if (pos == last && letter(peek())) fail("Expected separator after expression");
				final field = new Field(keyStart, key, value, start, last);
				node.fields.push(field);
				fields.set(start, field);
			} else node.children.push(block(keyStart, key, depth + 1));
		}
		node.end = last;
		return node;
	}

	public function replacement():Void {
		skip();
		expression(0, 0);
		if (peek() >= 0 || last != bytes.length) fail("Expected one expression without trailing trivia");
	}

	static function precedence(c:Int):Int {
		if (c == "+".code || c == "-".code) return 1;
		if (c == "*".code || c == "/".code) return 2;
		return 0;
	}

	function expression(minimum:Int, depth:Int):Expression {
		if (depth >= 64) fail("Expression nesting limit");
		var left = primary(depth);
		while (precedence(peek()) > minimum) {
			final p = precedence(peek());
			final op = bytes.getString(pos, 1);
			pos++;
			skip();
			left = Binary(op, left, expression(p, depth + 1));
		}
		return left;
	}

	function argumentsUntil(close:Int, depth:Int):Array<Expression> {
		final values:Array<Expression> = [];
		if (!take(close)) {
			do {
				values.push(expression(0, depth + 1));
			} while (take(",".code));
			require(close);
		}
		return values;
	}

	function primary(depth:Int):Expression {
		if (peek() == 34) return Text(quoted());
		if (take("-".code)) return Negative(expression(2, depth + 1));
		if (take("(".code)) {
			final value = expression(0, depth + 1);
			require(")".code);
			return value;
		}
		if (take("[".code)) return Items(argumentsUntil("]".code, depth));
		if (take("{".code)) {
			final entries:Map<String, Expression> = [];
			if (!take("}".code)) {
				do {
					final key = name();
					if (entries.exists(key)) fail('Duplicate record key $key');
					require("=".code);
					entries.set(key, expression(0, depth + 1));
				} while (take(",".code));
				require("}".code);
			}
			return Record(entries);
		}
		if (digit(peek())) {
			final start = pos;
			while (digit(peek())) pos++;
			if (peek() == ".".code) {
				pos++;
				if (!digit(peek())) fail("Expected decimal digits");
				while (digit(peek())) pos++;
			}
			// A numeric exponent must start with digits or a sign to distinguish suffixes like eV.
			if (peek() == "e".code || peek() == "E".code) {
				final following = at(pos + 1);
				if (digit(following) || following == "+".code || following == "-".code) {
					pos++;
					if (!digit(peek())) pos++;
					if (!digit(peek())) fail("Expected exponent digits");
					while (digit(peek())) pos++;
				}
			}
			final spelling = slice(start);
			if (letter(peek())) return Decimal(spelling, name());
			skip();
			return Decimal(spelling, "");
		}
		final first = pos;
		final key = name();
		return switch key {
			case "true": Boolean(true);
			case "false": Boolean(false);
			case "null": Nil;
			default:
				if (take("(".code)) return Call(key, argumentsUntil(")".code, depth));
				final path = [key];
				final spans:Array<TokenSpan> = [{start: first, end: last}];
				while (take(".".code)) {
					final start = pos;
					path.push(name());
					spans.push({start: start, end: last});
				}
				uses.push({parts: path.copy(), spans: spans});
				Path(path);
		}
	}
}
