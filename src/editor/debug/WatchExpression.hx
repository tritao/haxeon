package editor.debug;

import runtime.NumberText;
import std.text.StringBuilder;

/** An expression the user asks the debugger for: a watch, a hover, a breakpoint's condition, or the value to set. */
enum WatchExpression {
	EInt(value:Int);
	EFloat(value:Float);
	EString(value:String);
	EIdent(name:String);
	EArrayDecl(values:Array<WatchExpression>);
	EField(object:WatchExpression, name:String);

	/** `object?.name`. */
	ESafeField(object:WatchExpression, name:String);
	EArray(array:WatchExpression, index:WatchExpression);
	ECall(callee:WatchExpression, arguments:Array<WatchExpression>);
	EUnop(op:String, value:WatchExpression);
	EBinop(op:String, left:WatchExpression, right:WatchExpression);
	ETernary(condition:WatchExpression, yes:WatchExpression, no:WatchExpression);
}

/**
 * Reads a `WatchExpression`: Haxe's expressions without statements, assignments and function literals, and with the debugger's own
 * names, which hold a `$` (`$ret`, a map entry's `.$value`). Metadata before an expression is skipped.
 */
class WatchParser {
	/** The binary operators from the loosest to the tightest, each before those it is a prefix of. */
	static final BINARY = [
		["||"],
		["&&"],
		["==", "!=", "<=", ">=", "<", ">"],
		["|", "&", "^"],
		["<<", ">>>", ">>"],
		["+", "-"],
		["*", "/"],
		["%"]
	];

	/** The most operands an expression may have: reading and evaluating one recurses as deep as that, on the adapter's stack. */
	static inline final MAX_OPERANDS = 500;

	final text:String;

	/** The operands read so far. */
	var operands = 0;

	/** The text's bytes: every token but a name or a string is ASCII, so the parser reads byte by byte. */
	final bytes:std.text.Utf8Bytes;

	/** The byte the parser is at. */
	var pos = 0;

	/** The expression `text` is; throws a message when it is none. */
	public static function parse(text:String):WatchExpression {
		var parser = new WatchParser(text), result = parser.expression();
		parser.space();
		if (parser.pos < parser.bytes.length)
			parser.unexpected();
		return result;
	}

	function new(text:String) {
		this.text = text;
		bytes = text.utf8Bytes();
	}

	function expression():WatchExpression {
		var condition = binary(0);
		if (!match("?"))
			return condition;
		var yes = expression();
		expect(":");
		return ETernary(condition, yes, expression());
	}

	function binary(level:Int):WatchExpression {
		if (level == BINARY.length)
			return unary();
		var left = binary(level + 1);
		while (true) {
			var op = operator(BINARY[level]);
			if (op == null)
				return left;
			operand();
			left = EBinop(op, left, binary(level + 1));
		}
	}

	/** The operator of `operators` that comes next, taken, or null. `|` is not the start of `||`, nor `&` of `&&`, nor `<` of `<<`. */
	function operator(operators:Array<String>):Null<String> {
		space();
		for (op in operators) {
			if (!at(op))
				continue;
			var next = char(pos + op.byteLength());
			if (op.byteLength() == 1 && (next == char(pos)) && "|&<>".contains(op))
				continue;
			pos += op.byteLength();
			return op;
		}
		return null;
	}

	function operand():Void
		if (++operands > MAX_OPERANDS)
			throw new Exception("The expression is too long to evaluate");

	function unary():WatchExpression {
		operand();
		if (match("!"))
			return EUnop("!", unary());
		if (match("-"))
			return switch unary() {
				case EInt(value): EInt(-value);
				case EFloat(value): EFloat(-value);
				case value: EUnop("-", value);
			}
		if (match("@")) {
			match(":");
			name();
			if (char(pos) == "(".code) {
				pos++;
				list(")");
			}
			return unary();
		}
		return suffixes(primary());
	}

	function suffixes(value:WatchExpression):WatchExpression {
		while (true) {
			operand();
			if (match("?."))
				value = ESafeField(value, name());
			else if (match("."))
				value = EField(value, name());
			else if (match("[")) {
				value = EArray(value, expression());
				expect("]");
			} else if (match("("))
				value = ECall(value, list(")"));
			else
				return value;
		}
	}

	function primary():WatchExpression {
		if (match("(")) {
			var value = expression();
			expect(")");
			return value;
		}
		if (match("["))
			return EArrayDecl(list("]"));
		space();
		var code = char(pos);
		if (code == "\"".code || code == "'".code)
			return EString(string(code));
		return isDigit(code) || (code == ".".code && isDigit(char(pos + 1))) ? number() : EIdent(name());
	}

	/** Expressions between commas up to `end`, which is taken. */
	function list(end:String):Array<WatchExpression> {
		var values = [];
		if (match(end))
			return values;
		do values.push(expression()) while (match(","));
		expect(end);
		return values;
	}

	function number():WatchExpression {
		var start = pos;
		if (at("0x") || at("0X")) {
			pos += 2;
			if (!isHexDigit(char(pos)))
				unexpected();
			while (isHexDigit(char(pos)))
				pos++;
		} else {
			var float = false;
			while (isDigit(char(pos)))
				pos++;
			if (char(pos) == ".".code && isDigit(char(pos + 1))) {
				float = true;
				pos++;
				while (isDigit(char(pos)))
					pos++;
			}
			if ((char(pos) | 0x20) == "e".code) {
				float = true;
				pos++;
				if (char(pos) == "-".code || char(pos) == "+".code)
					pos++;
				while (isDigit(char(pos)))
					pos++;
			}
			if (float)
				return EFloat(NumberText.parseFloat(between(start, pos)));
		}
		var literal = between(start, pos), value = NumberText.parseIntPrefix(literal);
		if (value == null)
			throw new Exception('Invalid number $literal');
		return EInt(value);
	}

	function string(quote:Int):String {
		var result = new StringBuilder();
		pos++;
		// Where the run of bytes taken as they are starts.
		var run = pos;
		while (pos < bytes.length) {
			var code = char(pos++);
			if (code == quote) {
				result.append(between(run, pos - 1));
				return result.toString();
			}
			if (code == "\\".code) {
				result.append(between(run, pos - 1));
				code = char(pos++);
				switch code {
					case "n".code: code = "\n".code;
					case "r".code: code = "\r".code;
					case "t".code: code = "\t".code;
					case "0".code: code = 0;
					case "\\".code, "\"".code, "'".code:
					case _: throw new Exception("Invalid escape in a string");
				}
				result.appendChar(code);
				run = pos;
			}
		}
		throw new Exception("Unterminated string");
	}

	function name():String {
		space();
		var start = pos;
		while (isName(char(pos)))
			pos++;
		if (start == pos)
			unexpected();
		return between(start, pos);
	}

	function expect(token:String):Void
		if (!match(token))
			unexpected();

	/** Takes `token` when it comes next. */
	function match(token:String):Bool {
		space();
		if (!at(token))
			return false;
		pos += token.byteLength();
		return true;
	}

	function at(token:String):Bool {
		var expected = token.utf8Bytes();
		for (index in 0...expected.length)
			if (char(pos + index) != expected.get(index))
				return false;
		return true;
	}

	/** The text from byte `from` up to byte `to`. */
	function between(from:Int, to:Int):String
		return text.slice(bytes.textIndex(from), bytes.textIndex(to));

	function space():Void
		while (pos < bytes.length && char(pos) <= " ".code)
			pos++;

	/** The byte at `index`, or 0 past the end. */
	function char(index:Int):Int
		return index < bytes.length ? bytes.get(index) : 0;

	function unexpected():Void {
		if (pos >= bytes.length)
			throw new Exception('Unexpected end of "$text"');
		var at = bytes.textIndex(pos);
		throw new Exception('Unexpected "${text.slice(at, text.indexAfter(at))}" in "$text"');
	}

	static function isHexDigit(code:Int):Bool
		return isDigit(code) || (code | 0x20) >= "a".code && (code | 0x20) <= "f".code;

	static function isDigit(code:Int):Bool
		return code >= "0".code && code <= "9".code;

	static function isName(code:Int):Bool
		return isDigit(code) || (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
			|| code == "_".code || code == "$".code || code >= 0x80;
}
