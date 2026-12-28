package editor.debug;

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

	final text:String;
	var pos = 0;

	/** The expression `text` is; throws a message when it is none. */
	public static function parse(text:String):WatchExpression {
		var parser = new WatchParser(text), result = parser.expression();
		parser.space();
		if (parser.pos < text.length)
			parser.unexpected();
		return result;
	}

	function new(text:String)
		this.text = text;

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
			left = EBinop(op, left, binary(level + 1));
		}
	}

	/** The operator of `operators` that comes next, taken, or null. `|` is not the start of `||`, nor `&` of `&&`, nor `<` of `<<`. */
	function operator(operators:Array<String>):Null<String> {
		space();
		for (op in operators) {
			if (!at(op))
				continue;
			var next = char(pos + op.length);
			if (op.length == 1 && (next == char(pos)) && "|&<>".indexOf(op) >= 0)
				continue;
			pos += op.length;
			return op;
		}
		return null;
	}

	function unary():WatchExpression {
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
			while (isDigit(char(pos)) || (char(pos) | 0x20) >= "a".code && (char(pos) | 0x20) <= "f".code)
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
				return EFloat(Std.parseFloat(text.substring(start, pos)));
		}
		var literal = text.substring(start, pos), value = Std.parseInt(literal);
		if (value == null)
			throw new haxe.Exception('Invalid number $literal');
		return EInt(value);
	}

	function string(quote:Int):String {
		var result = new StringBuf();
		pos++;
		while (pos < text.length) {
			var code = char(pos++);
			if (code == quote)
				return result.toString();
			if (code == "\\".code) {
				code = char(pos++);
				switch code {
					case "n".code: code = "\n".code;
					case "r".code: code = "\r".code;
					case "t".code: code = "\t".code;
					case "0".code: code = 0;
					case "\\".code, "\"".code, "'".code:
					case _: throw new haxe.Exception("Invalid escape in a string");
				}
			}
			result.addChar(code);
		}
		throw new haxe.Exception("Unterminated string");
	}

	function name():String {
		space();
		var start = pos;
		while (isName(char(pos)))
			pos++;
		if (start == pos)
			unexpected();
		return text.substring(start, pos);
	}

	function expect(token:String):Void
		if (!match(token))
			unexpected();

	/** Takes `token` when it comes next. */
	function match(token:String):Bool {
		space();
		if (!at(token))
			return false;
		pos += token.length;
		return true;
	}

	inline function at(token:String):Bool
		return text.substr(pos, token.length) == token;

	function space():Void
		while (pos < text.length && char(pos) <= " ".code)
			pos++;

	/** The code unit at `index`, or 0 past the end. */
	function char(index:Int):Int
		return index < text.length ? StringTools.fastCodeAt(text, index) : 0;

	function unexpected():Void
		throw new haxe.Exception(pos < text.length
			? 'Unexpected "${text.charAt(pos)}" in "$text"' : 'Unexpected end of "$text"');

	static function isDigit(code:Int):Bool
		return code >= "0".code && code <= "9".code;

	static function isName(code:Int):Bool
		return isDigit(code) || (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code)
			|| code == "_".code || code == "$".code || code >= 0x80;
}
