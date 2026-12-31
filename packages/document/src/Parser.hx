package std.document;

import std.bytes.Bytes;
import std.document.Block.Item;
import std.document.Block.PathUse;
import std.document.Block.TokenSpan;
import std.document.Field.TrailingComma;
import std.expression.Expression;
import std.json.Json;

internal class ParseFailure extends Exception {
	public final problem:Problem;
	public function new(problem:Problem) {
		super(problem.message);
		this.problem = problem;
	}
}

/** Reads the syntax of one file. `Loader` puts files together and checks what spans them, such as repeated IDs. */
internal class Parser {
	static inline final ID_RULE = 'use letters, digits, "-" and "_", starting with a letter or digit';

	final file:SourceFile;
	final bytes:Bytes;
	var pos = 0;
	// Trivia belongs to the surrounding document, outside the value's range.
	var last = 0;
	// Comments skipped so far: a header or key without any can be written out again from its tokens.
	var comments = 0;
	var paths:Array<PathUse> = [];
	var references:Array<BlockReference> = [];
	var trailing:Array<TrailingComma> = [];

	public function new(file:SourceFile) {
		this.file = file;
		bytes = file.bytes;
	}

	/** Report the token at the cursor, or the given range. */
	@:noReturn function fail(message:String, ?start:Int, ?end:Int):Void {
		final from = start ?? pos;
		throw new ParseFailure(new Problem(from, message, length: (end ?? tokenEnd(from)) - from, file:));
	}
	function at(i:Int):Int return i < bytes.length ? bytes.get(i) : -1;
	function peek():Int return at(pos);
	function slice(start:Int):String return bytes.getString(start, pos - start);
	static function digit(c:Int):Bool return c >= 48 && c <= 57;
	static function letter(c:Int):Bool return c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);

	static function idCharacter(c:Int):Bool return digit(c) || letter(c) || c == "-".code;

	internal static function identifier(text:String):Bool {
		final data = Bytes.ofString(text);
		if (data.length == 0 || !letter(data.get(0))) return false;
		for (i in 1...data.length) {
			if (!digit(data.get(i)) && !letter(data.get(i))) return false;
		}
		return true;
	}

	internal static function blockId(text:String):Bool {
		final data = Bytes.ofString(text);
		if (data.length == 0 || data.get(0) == "-".code || data.get(0) == "_".code) return false;
		for (i in 0...data.length) {
			if (!idCharacter(data.get(i))) return false;
		}
		return true;
	}

	/** Past the word at `start`, or the one character of any other token, whole in UTF-8. */
	function tokenEnd(start:Int):Int {
		var end = start;
		if (letter(at(end)) || digit(at(end))) {
			while (letter(at(end)) || digit(at(end))) end++;
			return end;
		}
		if (end < bytes.length) end++;
		while ((at(end) & 192) == 128 && end < bytes.length) end++;
		return end;
	}

	function found():String {
		if (peek() < 0) return "the end of the source";
		return peek() == 34 ? "a string" : '"' + file.slice(pos, tokenEnd(pos)) + '"';
	}

	function skip():Void {
		last = pos;
		while (true) {
			final c = peek();
			if (c == 32 || c == 9 || c == 10 || c == 13) pos++;
			else if (c == "/".code && at(pos + 1) == "/".code) {
				while (peek() >= 0 && peek() != 10 && peek() != 13) pos++;
				comments++;
			} else if (c == "/".code && at(pos + 1) == "*".code) {
				final start = pos;
				pos += 2;
				while (peek() != "*".code || at(pos + 1) != "/".code) {
					if (peek() < 0) fail('Unclosed comment: missing "*/"', start, start + 2);
					pos++;
				}
				pos += 2;
				comments++;
			} else {
				break;
			}
		}
	}

	function take(c:Int):Bool {
		if (peek() != c) return false;
		pos++;
		skip();
		return true;
	}
	function require(token:Int):Void {
		if (!take(token)) fail('Expected "${String.fromCharCode(token)}", found ${found()}');
	}
	function name():String {
		if (!letter(peek())) fail('Expected a name, found ${found()}');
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
			if (peek() < 0) fail("Unclosed string: missing \"", start, start + 1);
			pos++;
		}
		pos++;
		final text = switch Json.parse(slice(start)) {
			case Ok(Text(value)): value;
			default: fail("Invalid string: check its escapes", start, pos);
		}
		skip();
		return text;
	}

	/** Whether an ID may end here: at a space, a comment, a bracket, a comma, a string, or `.` in an expression. */
	function idBoundary(allowMember:Bool = false):Bool {
		final c = peek();
		if (allowMember && c == ".".code) return true;
		if (c == "/".code) return at(pos + 1) == "/".code || at(pos + 1) == "*".code;
		return c <= 32 || c == 34 || c == "{".code || c == "}".code || c == "[".code || c == "]".code || c == "(".code
			|| c == ")".code || c == ",".code;
	}

	/** An ID after `#`, in a block's header or as a value. */
	function identity(allowMember:Bool = false):String {
		final hash = pos++;
		final start = pos;
		if (digit(peek()) || (letter(peek()) && peek() != "_".code)) {
			while (idCharacter(peek())) pos++;
		}
		if (pos == start || !idBoundary(allowMember)) {
			if (idBoundary(allowMember)) {
				fail('Empty block ID: write its name after "#", as in #north-wall', hash,
					start);
			}
			final wrong = file.slice(pos, idCharacter(peek()) ? pos + 1 : tokenEnd(pos));
			while (!idBoundary(allowMember)) pos++;
			fail('Invalid block ID "${slice(hash)}": "$wrong" is not allowed there; $ID_RULE', hash, pos);
		}
		final id = slice(start);
		skip();
		return id;
	}

	public function document():Void {
		skip();
		while (peek() >= 0) item(null, 0);
	}

	/** One field, nested block or directive of `owner`, or of the file outside any block. */
	function item(owner:Null<Block>, depth:Int):Void {
		final items = owner == null ? file.items : owner.body;
		if (!letter(peek())) unexpected(owner);
		final start = pos;
		final before = comments;
		final key = name();
		if (key == "defaults" && letter(peek())) {
			items.push(Defaults(defaults(owner, start, before)));
			return;
		}
		if (key == "let" && letter(peek())) {
			items.push(Let(letBinding(owner, start, before)));
			return;
		}
		final labels:Array<String> = [];
		final spans:Array<TokenSpan> = [];
		while (peek() == 34) {
			final at = pos;
			labels.push(quoted());
			spans.push({start: at, end: last});
		}
		// `import "x" { ... }` stays a block of that kind.
		if (key == "import" && labels.length == 1 && peek() != "{".code && peek() != "#".code) {
			items.push(Include(new Import(labels[0], file, start, spans[0].start, spans[0].end, comments == before)));
			return;
		}
		if (labels.length == 0 && peek() == "=".code) {
			if (owner == null) fail('Field "$key" is outside any block: move it inside the braces of one', start);
			assignment(owner, key, start, before);
			return;
		}
		final node = block(start, before, key, labels, spans, depth);
		items.push(Nested(node));
	}

	@:noReturn function unexpected(owner:Null<Block>):Void {
		final c = peek();
		if (owner == null) {
			if (c == "}".code) fail('Unmatched "}": no block is open here');
			fail('Expected a block, found ${found()}');
		}
		if (c == ",".code || c == ";".code) fail('Unexpected ${found()}: a space or line break separates fields');
		if (c == 34 || c == "#".code) fail('Expected a block kind or field name before ${found()} in ${owner.title()}');
		fail('Expected a field, a nested block or "}" in ${owner.title()}, found ${found()}');
	}

	function assignment(owner:Block, key:String, keyStart:Int, before:Int):Void {
		if (owner.field(key) != null) fail('Duplicate field "$key" in ${owner.title()}', keyStart);
		require("=".code);
		final plain = comments == before;
		if (peek() < 0 || peek() == "}".code) fail('Field "$key" has no value: found ${found()} after "="');
		final start = pos;
		paths = owner.references;
		references = owner.blockReferences;
		trailing = [];
		final value = expression(0, 0);
		if (pos == last && letter(peek())) fail('Expected a space or line break after the value of "$key"');
		final field = new Field(file, keyStart, key, value, start, last, plain, trailing);
		owner.fields.push(field);
		owner.body.push(Assign(field));
	}

	/** `let name = expr`, from the binding name. */
	function letBinding(owner:Null<Block>, letStart:Int, before:Int):LetBinding {
		final nameStart = pos;
		final bindingName = name();
		final declared = owner == null ? file.locals : owner.locals;
		if (declared.exists(existing -> existing.name == bindingName))
			fail('Duplicate let "$bindingName" here', nameStart);
		if (peek() != "=".code) fail('Expected "=" after "let $bindingName", found ${found()}');
		require("=".code);
		final plain = comments == before;
		if (peek() < 0 || peek() == "}".code)
			fail('Let "$bindingName" has no value: found ${found()} after "="');
		final start = pos;
		paths = owner == null ? file.localReferences : owner.references;
		references = owner == null ? file.localBlockReferences : owner.blockReferences;
		trailing = [];
		final value = expression(0, 0);
		if (pos == last && letter(peek()))
			fail('Expected a space or line break after the value of "let $bindingName"');
		final binding = new LetBinding(file, letStart, nameStart, bindingName, value, start, last, plain, trailing);
		final all = (owner == null ? file.bindings : owner.bindings) ?? [];
		all.push(binding);
		if (owner == null) file.bindings = all;
		else owner.bindings = all;
		return binding;
	}

	/** `defaults KIND { field = value ... }`, from the kind. */
	function defaults(owner:Null<Block>, start:Int, before:Int):Block {
		final kindStart = pos;
		final kind = name();
		final all = owner == null ? file.defaults : owner.defaults;
		if (all.exists(rule -> rule.kind == kind)) {
			fail('Duplicate defaults for "$kind" here: merge the two',
				kindStart);
		}
		final rule = new Block(file, start, kind, [], null, [], null);
		enter(rule, before, 'defaults $kind');
		while (!close(rule, 'defaults $kind')) {
			final at = pos;
			if (!letter(peek())) unexpected(rule);
			final mark = comments;
			final key = name();
			if (peek() != "=".code) fail('defaults $kind can only hold fields: expected "=" after "$key"', at);
			assignment(rule, key, at, mark);
		}
		all.push(rule);
		return rule;
	}

	function block(start:Int, before:Int, kind:String, labels:Array<String>, spans:Array<TokenSpan>,
			depth:Int):Block {
		if (depth >= 64) fail("Block nesting limit", start);
		var id:Null<String> = null;
		var idSpan:Null<TokenSpan> = null;
		if (peek() == "#".code) {
			final hash = pos;
			id = identity();
			idSpan = {start: hash, end: last};
			if (peek() == 34) fail('Labels come before the ID: move this one ahead of "#$id"');
			if (peek() == "#".code) fail('Block already has the ID "#$id"');
		}
		final node = new Block(file, start, kind, labels, id, spans, idSpan);
		if (labels.length == 0 && id == null && peek() != "{".code)
			fail('Expected "=" or "{" after "$kind", found ${found()}');
		enter(node, before, node.title());
		while (!close(node, node.title())) item(node, depth + 1);
		return node;
	}

	function enter(node:Block, before:Int, title:String):Void {
		if (peek() != "{".code) fail('Expected "{" to open $title, found ${found()}');
		node.plain = comments == before;
		node.headerEnd = last;
		node.open = pos;
		take("{".code);
	}

	function close(node:Block, title:String):Bool {
		if (peek() < 0) fail('Unclosed $title: missing the "}" for this "{"', node.open, node.open + 1);
		if (!take("}".code)) return false;
		node.end = last;
		return true;
	}

	public function replacement():Void {
		skip();
		expression(0, 0);
		if (peek() >= 0 || last != bytes.length) fail("Expected one expression without trailing trivia");
	}

	static inline final COMPARISON = 3;
	/** Tighter than any binary operator: what a prefix operator applies to. */
	static inline final UNARY = 6;

	/** The binary operator at the cursor, or an empty string. */
	function operator():String {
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
			if ((following == "=".code && nextFollowing != "=".code) || following == "{".code) return "";
			return "in";
		}
		return switch c {
			case "+".code | "-".code | "*".code | "/".code: String.fromCharCode(c);
			case "<".code | ">".code: String.fromCharCode(c) + (next == "=".code ? "=" : "");
			case "=".code | "!".code if (next == "=".code): String.fromCharCode(c) + "=";
			case "&".code | "|".code if (next == c): c == "&".code ? "&&" : "||";
			default: "";
		}
	}

	static function precedence(op:String):Int {
		return switch op {
			case "||": 1;
			case "&&": 2;
			case "==" | "!=" | "<" | "<=" | ">" | ">=" | "in": COMPARISON;
			case "+" | "-": 4;
			case "*" | "/": 5;
			default: 0;
		}
	}

	function expression(minimum:Int, depth:Int):Expression {
		if (depth >= 64) fail("Expression nesting limit");
		var left = primary(depth);
		var compared = false;
		while (true) {
			final op = operator();
			final p = precedence(op);
			if (p <= minimum) return left;
			if (p == COMPARISON) {
				// `a < b < c` would compare a boolean with c.
				if (compared) fail('Comparisons do not chain: join two with "&&"', pos, pos + op.byteLength());
				compared = true;
			}
			pos += op.byteLength();
			skip();
			left = Binary(op, left, expression(p, depth + 1));
		}
	}

	/** Whether another element follows in the brackets opened at `open`. The comma after the last one is optional. */
	function another(open:Int, close:Int):Bool {
		final comma = pos;
		if (!take(",".code)) return false;
		if (peek() != close) return true;
		trailing.push({open: open, comma: comma, close: pos});
		return false;
	}

	function argumentsUntil(close:Int, depth:Int):Array<Expression> {
		final values:Array<Expression> = [];
		if (!take(close)) {
			do {
				values.push(expression(0, depth + 1));
			} while (take(",".code));
			closing(close);
		}
		return values;
	}

	function closing(close:Int):Void {
		if (!take(close)) fail('Expected "," or "${String.fromCharCode(close)}", found ${found()}');
	}

	/** The rest of `if (condition) value else value`, from the "(". */
	function conditional(depth:Int):Expression {
		take("(".code);
		final condition = expression(0, depth + 1);
		require(")".code);
		final then = expression(0, depth + 1);
		final start = pos;
		if (!letter(peek()) || name() != "else")
			fail('Expected "else" after the first value of an "if"', start);
		return Conditional(condition, then, expression(0, depth + 1));
	}

	function primary(depth:Int):Expression {
		if (peek() == 34) return Text(quoted());
		if (peek() == "#".code) {
			final start = pos;
			final id = identity(true);
			references.push(new BlockReference(id, file, start, last));
			if (take(".".code)) {
				final parts = [name()];
				while (take(".".code)) parts.push(name());
				return ReferencePath(id, parts);
			}
			return Reference(id);
		}
		if (take("-".code)) return Negative(expression(UNARY, depth + 1));
		if (take("!".code)) return Not(expression(UNARY, depth + 1));
		if (take("(".code)) {
			final value = expression(0, depth + 1);
			require(")".code);
			return value;
		}
		final open = pos;
		if (take("[".code)) {
			final values:Array<Expression> = [];
			if (!take("]".code)) {
				do {
					values.push(expression(0, depth + 1));
				} while (another(open, "]".code));
				closing("]".code);
			}
			return Items(values);
		}
		if (take("{".code)) {
			final entries:Map<String, Expression> = [];
			if (!take("}".code)) {
				do {
					final start = pos;
					final key = name();
					if (entries.exists(key)) fail('Duplicate record key "$key"', start);
					require("=".code);
					entries.set(key, expression(0, depth + 1));
				} while (another(open, "}".code));
				closing("}".code);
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
		if (!letter(peek())) fail('Expected a value, found ${found()}');
		final first = pos;
		final key = name();
		return switch key {
			case "true": Boolean(true);
			case "false": Boolean(false);
			case "null": Nil;
			// Not reserved otherwise: `if` alone and `if.x` are paths.
			case "if" if (peek() == "(".code): conditional(depth);
			default:
				if (take("(".code)) return Call(key, argumentsUntil(")".code, depth));
				final path = [key];
				final spans:Array<TokenSpan> = [{start: first, end: last}];
				while (take(".".code)) {
					final start = pos;
					path.push(name());
					spans.push({start: start, end: last});
				}
				paths.push({parts: path.copy(), spans: spans});
				Path(path);
		}
	}
}
