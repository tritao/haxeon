package compiler.core;

import compiler.core.Diagnostic.CompileError;
import compiler.core.DynamicJson;
import compiler.core.Source.SourceFile;
import std.bytes.Bytes;

/** One HXON expression. */
enum HxonExpr {
	/** A number as written, with its unit suffix, empty for none. */
	Decimal(spelling:String, suffix:String);

	Text(value:String);
	Boolean(value:Bool);
	Nil;
	Path(parts:Array<String>);
	Reference(id:String);
	Items(values:Array<HxonTerm>);
	Record(fields:Array<HxonField>);
	Call(name:String, arguments:Array<HxonTerm>);
	Negative(operand:HxonTerm);
	Not(operand:HxonTerm);
	Binary(op:String, left:HxonTerm, right:HxonTerm);
	Conditional(condition:HxonTerm, then:HxonTerm, otherwise:HxonTerm);
}

/** An expression and its half-open byte range. */
typedef HxonTerm = {
	final start:Int;
	final end:Int;
	final expression:HxonExpr;
}

/** `name = value`, in a block or a record, and where its name is. */
typedef HxonField = {
	final name:String;
	final start:Int;
	final value:HxonTerm;
}

/** `import "target"`, standing before the child or root block `before`. */
typedef HxonImport = {
	final target:String;
	final start:Int;
	final end:Int;
	final before:Int;
}

typedef HxonBlock = {
	final file:SourceFile;
	final start:Int;
	final kind:String;
	final labels:Array<String>;
	final id:Null<String>;
	final fields:Array<HxonField>;
	final locals:Array<HxonField>;
	final children:Array<HxonBlock>;
	final imports:Array<HxonImport>;
}

/** One HXON file, and what it holds outside any block. */
typedef HxonFile = {
	final source:SourceFile;
	final roots:Array<HxonBlock>;
	final locals:Array<HxonField>;
	final imports:Array<HxonImport>;
}

/** What a reader takes beyond blocks, fields and expressions. */
enum HxonDialect {
	/** A `.schema.hxon` contract: one file, as `packages/document` parses it. */
	Schema;

	/**
	 * A document `Embed.hxon` reads: imports, and two forms only a constant needs, `condition ? a : b` beside
	 * `if (condition) a else b`, and a unit over a unit (`7850kg/m3`).
	 */
	Embedded;
}

/**
 * The HXON grammar of `packages/document/src/Parser.hx`, which neither the compiler nor the build tool can use, less `defaults`
 * blocks and `#id.field` paths. The two accept the same schemas. An error is a `CompileError` in the file read.
 */
class HxonParser {
	final file:SourceFile;
	final bytes:Bytes;
	final dialect:HxonDialect;
	final ids:Map<String, Bool> = [];
	var pos = 0;
	var last = 0;

	/** The names `let` binds in this file, and in the scopes it is imported into. */
	final bound:Map<String, Bool> = [];

	/** The names read as the lower part of a unit over a unit. */
	final divisors:Array<String> = [];

	/** `bound` are the names `let` binds where the file is imported: `4mm/s` divides by the `let s`, not by seconds. */
	public function new(file:SourceFile, dialect:HxonDialect, ?bound:Map<String, Bool>) {
		this.file = file;
		this.bytes = file.bytes;
		this.dialect = dialect;
		if (bound != null)
			for (name => _ in bound)
				this.bound.set(name, true);
	}

	function fail(message:String):Dynamic {
		var end = pos;
		while (letter(at(end)) || digit(at(end)))
			end++;
		if (end == pos && end < bytes.length)
			end++;
		throw new CompileError(new Diagnostic(DiagnosticCode.SYNTAX_ERROR, message, file.span(pos, end)));
	}

	inline function at(i:Int):Int
		return i < bytes.length ? bytes.get(i) : -1;

	inline function peek():Int
		return at(pos);

	inline function slice(start:Int):String
		return bytes.getString(start, pos - start);

	static inline function digit(c:Int):Bool
		return c >= 48 && c <= 57;

	static inline function letter(c:Int):Bool
		return c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

	/** What is at the cursor, for messages. */
	function found():String {
		if (peek() < 0)
			return "the end of the source";
		if (peek() == 34)
			return "a string";
		var end = pos;
		while (letter(at(end)) || digit(at(end)))
			end++;
		if (end == pos)
			end++;
		while (end < bytes.length && (at(end) & 192) == 128)
			end++;
		return '"' + bytes.getString(pos, end - pos) + '"';
	}

	function skip():Void {
		last = pos;
		while (true) {
			var c = peek();
			if (c == 32 || c == 9 || c == 10 || c == 13)
				pos++;
			else if (c == "/".code && at(pos + 1) == "/".code) {
				while (peek() >= 0 && peek() != 10 && peek() != 13)
					pos++;
			} else if (c == "/".code && at(pos + 1) == "*".code) {
				pos += 2;
				while (peek() != "*".code || at(pos + 1) != "/".code) {
					if (peek() < 0)
						fail("Unclosed comment");
					pos++;
				}
				pos += 2;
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
		var start = pos;
		while (letter(peek()) || digit(peek()))
			pos++;
		var value = slice(start);
		skip();
		return value;
	}

	function quoted():String {
		var start = pos++;
		while (peek() != 34) {
			if (peek() == 92)
				pos++;
			if (peek() < 0)
				fail("Unclosed string");
			pos++;
		}
		pos++;
		var raw = slice(start);
		var decoded:Dynamic;
		try {
			decoded = DynamicJson.parse(raw);
		} catch (_:Exception) {
			fail("Invalid string");
			return "";
		}
		if (!(decoded is String))
			fail("Invalid string");
		skip();
		return cast decoded;
	}

	/** Whether an ID may end here: at a space, a comment, a bracket, a comma or a string. */
	function idBoundary():Bool {
		var c = peek();
		if (c == "/".code)
			return at(pos + 1) == "/".code || at(pos + 1) == "*".code;
		return c <= 32 || c == 34 || c == "{".code || c == "}".code || c == "[".code || c == "]".code || c == "(".code
			|| c == ")".code || c == ",".code;
	}

	/** An ID after `#`, in a block's header or as a value. */
	function identity():String {
		var hash = pos++;
		var start = pos;
		if (digit(peek()) || (letter(peek()) && peek() != "_".code))
			while (digit(peek()) || letter(peek()) || peek() == "-".code)
				pos++;
		if (pos == start || !idBoundary()) {
			while (!idBoundary())
				pos++;
			var text = slice(hash);
			pos = hash;
			fail(text == "#" ? 'Empty block ID: write its name after "#"'
				: 'Invalid block ID "$text": use letters, digits, "-" and "_", starting with a letter or digit');
		}
		var id = slice(start);
		skip();
		return id;
	}

	/** The blocks, bindings and imports of the file. Only a file another imports may hold none. */
	public function parseFile(imported:Bool = false):HxonFile {
		var roots:Array<HxonBlock> = [], locals:Array<HxonField> = [], imports:Array<HxonImport> = [];
		var seenLocals:Map<String, Bool> = [];
		skip();
		if (peek() < 0 && !imported)
			fail("Empty HXON document");
		while (peek() >= 0) {
			var start = pos;
			var key = name();
			if (key == "let" && letter(peek()))
				letBinding(seenLocals, locals);
			else
				item(start, key, 0, roots, imports);
		}
		// A `let` may follow its use, so a name is only known to divide once the whole file is read.
		for (divisor in divisors)
			if (bound.exists(divisor))
				return new HxonParser(file, dialect, bound).parseFile(imported);
		return {source: file, roots: roots, locals: locals, imports: imports};
	}

	/** `let name = expr`, from the binding name. */
	function letBinding(seenLocals:Map<String, Bool>, locals:Array<HxonField>):Void {
		if (dialect == Schema)
			fail("A schema cannot hold a let binding");
		var nameStart = pos;
		var bindingName = name();
		if (seenLocals.exists(bindingName))
			fail('Duplicate let "$bindingName" here');
		seenLocals.set(bindingName, true);
		bound.set(bindingName, true);
		require("=".code);
		var value = expression(0, 0);
		if (pos == last && letter(peek()))
			fail("Expected separator after expression");
		locals.push({name: bindingName, start: nameStart, value: value});
	}

	/** A block or an import, from what follows its first word, into the list it belongs to. */
	function item(start:Int, kind:String, depth:Int, blocks:Array<HxonBlock>, imports:Array<HxonImport>):Void {
		var labels:Array<String> = [];
		var target = pos;
		while (peek() == 34)
			labels.push(quoted());
		// `import "x" { ... }` stays a block of that kind.
		if (kind == "import" && labels.length == 1 && peek() != "{".code && peek() != "#".code) {
			if (dialect == Schema)
				fail("A schema is one file and cannot import");
			imports.push({
				target: labels[0],
				start: target,
				end: last,
				before: blocks.length
			});
		} else
			blocks.push(block(start, kind, labels, depth));
	}

	function block(offset:Int, kind:String, labels:Array<String>, depth:Int):HxonBlock {
		if (depth >= 64)
			fail("Block nesting limit");
		var id:Null<String> = null;
		if (peek() == "#".code) {
			var start = pos;
			id = identity();
			if (ids.exists(id)) {
				pos = start;
				fail('Duplicate block ID "#$id"');
			}
			ids.set(id, true);
		}
		var open = pos;
		if (peek() != "{".code)
			fail('Expected "{" to open $kind, found ${found()}');
		require("{".code);
		var seen:Map<String, Bool> = [];
		var seenLocals:Map<String, Bool> = [];
		var fields:Array<HxonField> = [];
		var locals:Array<HxonField> = [];
		var children:Array<HxonBlock> = [];
		var imports:Array<HxonImport> = [];
		while (!take("}".code)) {
			if (peek() < 0) {
				pos = open;
				fail('Unclosed $kind: missing the "}" for this "{"');
			}
			var keyStart = pos;
			var key = name();
			if (key == "defaults" && letter(peek()))
				fail(dialect == Schema ? "A schema cannot hold a defaults block: give the field a default"
					: "Embedded HXON cannot hold a defaults block: give the struct's field a default");
			if (key == "let" && letter(peek())) {
				letBinding(seenLocals, locals);
				continue;
			}
			if (take("=".code)) {
				if (seen.exists(key))
					fail('Duplicate field "$key" in $kind');
				seen.set(key, true);
				var value = expression(0, 0);
				if (pos == last && letter(peek()))
					fail("Expected separator after expression");
				fields.push({name: key, start: keyStart, value: value});
			} else
				item(keyStart, key, depth + 1, children, imports);
		}
		return {
			file: file,
			start: offset,
			kind: kind,
			labels: labels,
			id: id,
			fields: fields,
			locals: locals,
			children: children,
			imports: imports
		};
	}

	static inline final COMPARISON = 3;

	/** Tighter than any binary operator: what a prefix operator applies to. */
	static inline final UNARY = 6;

	/** The binary operator at the cursor, or an empty string. */
	function binaryOperator():String {
		var c = peek(), next = at(pos + 1);
		if (c == "i".code && next == "n".code && !letter(at(pos + 2)) && !digit(at(pos + 2))) {
			// `in` is not reserved: do not consume a following `in = ...` field or `in { ... }` block.
			var saved = pos, savedLast = last;
			pos += 2;
			skip();
			var following = peek(), nextFollowing = at(pos + 1);
			pos = saved;
			last = savedLast;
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

	function expression(minimum:Int, depth:Int):HxonTerm {
		if (depth >= 64)
			fail("Expression nesting limit");
		var start = pos,
			left:HxonTerm = {expression: primary(depth), start: start, end: last},
			compared = false;
		while (true) {
			var op = binaryOperator(), p = precedence(op);
			if (p <= minimum) {
				if (minimum > 0 || dialect == Schema || !take("?".code))
					return left;
				var then = expression(0, depth + 1);
				require(":".code);
				var otherwise = expression(0, depth + 1);
				return {expression: Conditional(left, then, otherwise), start: start, end: last};
			}
			if (p == COMPARISON) {
				if (compared)
					fail('Comparisons do not chain: join two with "&&"');
				compared = true;
			}
			pos += op.byteLength();
			skip();
			var right = expression(p, depth + 1);
			left = {expression: Binary(op, left, right), start: start, end: last};
		}
	}

	/** Whether another element follows before `close`. The comma after the last one is optional. */
	function another(close:Int):Bool
		return take(",".code) && peek() != close;

	/** The rest of `if (condition) value else value`, from the "(". */
	function conditional(depth:Int):HxonExpr {
		require("(".code);
		var condition = expression(0, depth + 1);
		require(")".code);
		var then = expression(0, depth + 1), start = pos;
		if (!letter(peek()) || name() != "else") {
			pos = start;
			fail('Expected "else" after the first value of an "if"');
		}
		return Conditional(condition, then, expression(0, depth + 1));
	}

	/** The arguments of a call, after its "(". */
	function callArguments(depth:Int):Array<HxonTerm> {
		var values:Array<HxonTerm> = [];
		if (!take(")".code)) {
			do {
				values.push(expression(0, depth + 1));
			} while (take(",".code));
			require(")".code);
		}
		return values;
	}

	function primary(depth:Int):HxonExpr {
		if (peek() == 34)
			return Text(quoted());
		if (peek() == "#".code)
			return Reference(identity());
		if (take("-".code))
			return Negative(expression(UNARY, depth + 1));
		if (take("!".code))
			return Not(expression(UNARY, depth + 1));
		if (take("(".code)) {
			var value = expression(0, depth + 1);
			require(")".code);
			return value.expression;
		}
		if (take("[".code)) {
			var values:Array<HxonTerm> = [];
			if (!take("]".code)) {
				do {
					values.push(expression(0, depth + 1));
				} while (another("]".code));
				require("]".code);
			}
			return Items(values);
		}
		if (take("{".code)) {
			var entries:Array<HxonField> = [], seen:Map<String, Bool> = [];
			if (!take("}".code)) {
				do {
					var start = pos, key = name();
					if (seen.exists(key))
						fail('Duplicate record key $key');
					seen.set(key, true);
					require("=".code);
					entries.push({name: key, start: start, value: expression(0, depth + 1)});
				} while (another("}".code));
				require("}".code);
			}
			return Record(entries);
		}
		if (digit(peek())) {
			var start = pos;
			while (digit(peek()))
				pos++;
			if (peek() == ".".code) {
				pos++;
				if (!digit(peek()))
					fail("Expected decimal digits");
				while (digit(peek()))
					pos++;
			}
			if (peek() == "e".code || peek() == "E".code) {
				var following = at(pos + 1);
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
			var spelling = slice(start);
			if (letter(peek())) {
				var unit = pos, suffix = name();
				// Written without a space, `/unit` belongs to the suffix, unless a `let` gives the name a value to divide by.
				if (dialect == Embedded && pos == last && peek() == "/".code && letter(at(pos + 1))) {
					var slash = pos, divisorStart = ++pos;
					while (letter(peek()) || digit(peek()))
						pos++;
					var divisor = slice(divisorStart);
					if (HxonEmbed.siUnit(divisor) == null || bound.exists(divisor))
						pos = slash;
					else {
						divisors.push(divisor);
						suffix = slice(unit);
						skip();
					}
				}
				return Decimal(spelling, suffix);
			}
			skip();
			return Decimal(spelling, "");
		}
		if (!letter(peek()))
			fail('Expected a value, found ${found()}');
		var key = name();
		return switch key {
			case "true": Boolean(true);
			case "false": Boolean(false);
			case "null": Nil;
			case "if" if (peek() == "(".code): conditional(depth);
			default:
				if (take("(".code))
					return Call(key, callArguments(depth));
				var path = [key];
				while (take(".".code))
					path.push(name());
				Path(path);
		};
	}
}
