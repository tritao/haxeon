package std.schema;

import std.bytes.Bytes;
import std.json.Json;
import std.regex.Regex;
import std.schema.HxonAssist.HxonScan;

/** What a token of HXON text is, as a source view colors it and finds references by it. */
enum HxonCodeTokenKind {
	/** A line or block comment. */
	Comment;
	/** A quoted text that names no block. */
	StringValue;
	/** A number, without its unit. */
	NumberValue;
	/** The unit right after a number. */
	Unit;
	/** The kind in a block's header, `defaults` or `import`. */
	Declaration;
	/** The name of a field that is assigned. */
	Field;
	/** The `#id` in a block's header. */
	Id;
	/** A value that names a block, whose ID is the token's `target`. */
	Reference;
	/** `true`, `false` or `null`. */
	Literal;
	/** Punctuation, an operator, or a word in a formula. */
	Symbol;
}

/** One token of HXON text, in Unicode codepoint offsets. */
class HxonCodeToken {
	/** What it is. */
	public private(set) var kind:HxonCodeTokenKind;

	/** The offset past its last codepoint. */
	public final end:Int;

	/** For a `Reference`, the ID of the block it names, without `#`; null otherwise. */
	public private(set) var target:Null<String> = null;

	/** A token of `kind` whose text starts at the codepoint `start`. */
	public function new(kind:HxonCodeTokenKind, public final text:String, public final start:Int) {
		this.kind = kind;
		end = start + text.codePointCount();
	}

	/** Settles what the token is, once those around it are known. */
	internal function become(kind:HxonCodeTokenKind, ?target:String):Void {
		this.kind = kind;
		this.target = target;
	}
}

/** One block of HXON text, found from its tokens. The text need not parse. */
class HxonSourceBlock {
	/** The past-the-end offset of its closing brace, or one past the text's end while the block is open. */
	public private(set) var end:Int;

	/** A block whose header starts with `header` and whose body starts at `open`, inside `parent`. */
	public function new(public final header:HxonCodeToken, public final parent:Null<HxonSourceBlock>,
			public final open:Int, end:Int, public final label:String, public final id:Null<HxonCodeToken>) {
		this.end = end;
	}

	/** Ends the block at the offset past its closing brace. */
	internal function close(end:Int):Void this.end = end;

	/** Its kind, first label and `#id`, as an outline or breadcrumb shows them. */
	public function description():String
		return header.text + (label == "" ? "" : " " + label) + (id == null ? "" : "  " + id.text);
}

/**
 * The tokens and blocks of one HXON text, for a source view: what to color, which block an offset is in and which block a
 * reference names. Offsets are Unicode codepoints, as text fields use them; `toByteOffset` and `toCodepointOffset` convert
 * them for `HxonAssist`, which counts UTF-8 bytes and answers what needs a schema or another file.
 */
class HxonCodeIndex {
	@:processWide("a compiled pattern: matching only fills its automata, which lock themselves")
	static final scan = Regex.compile('\\s+|//[^\\r\\n]*|/\\*[\\s\\S]*?(?:\\*/|$)|"(?:\\\\[\\s\\S]|[^"\\\\\\r\\n])*"?|'
		+ '#[A-Za-z0-9][A-Za-z0-9_-]*|[0-9]+(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|[A-Za-z_][A-Za-z_0-9]*|[\\s\\S]')
		.unwrap();

	/** The text indexed. */
	public final source:String;

	/** The schema whose reference fields were recognized, or null. */
	public final schema:Null<Schema>;

	final tokens:Array<HxonCodeToken> = [];
	final blocks:Array<HxonSourceBlock> = [];
	final definitions:Map<String, HxonSourceBlock> = [];

	/** Indexes `source`. With a `schema`, the quoted IDs in its reference fields are references too. */
	public function new(source:String, ?schema:Schema) {
		this.source = source;
		this.schema = schema;
		final significant = tokenize();
		final end = source.codePointCount() + 1;
		final braces:Array<Null<HxonSourceBlock>> = [];
		var block:Null<HxonSourceBlock> = null;
		for (i in 0...significant.length) {
			classify(significant, i, block);
			final token = significant[i];
			if (token.text == "{") {
				final opened = openBlock(significant, i, block, end);
				if (opened != null) {
					blocks.push(opened);
					block = opened;
					final id = (opened.id?.text ?? "").removePrefix("#");
					if (id != "" && !definitions.exists(id)) definitions.set(id, opened);
				}
				braces.push(opened);
			} else if (token.text == "}" && braces.length > 0) {
				final closing = braces.pop();
				if (closing != null) {
					closing.close(token.end);
					block = closing.parent;
				}
			}
		}
	}

	/** Reads every token, and returns those that are not comments. */
	function tokenize():Array<HxonCodeToken> {
		final significant:Array<HxonCodeToken> = [];
		var at = 0;
		for (match in scan.findAll(source)) {
			final text = match.value();
			if (text.trim() == "") {
				at += text.codePointCount();
				continue;
			}
			final previous = significant.length == 0 ? null : significant[significant.length - 1];
			final token = new HxonCodeToken(lexicalKind(text, at, previous), text, at);
			tokens.push(token);
			if (token.kind != Comment) significant.push(token);
			at = token.end;
		}
		return significant;
	}

	static function lexicalKind(text:String, at:Int, previous:Null<HxonCodeToken>):HxonCodeTokenKind {
		if (text.startsWith("//") || text.startsWith("/*")) return Comment;
		if (text == "true" || text == "false" || text == "null") return Literal;
		final first = text.codePointAt(text.startIndex());
		if (first == "\"".code) return StringValue;
		if (first == "#".code) return text == "#" ? Symbol : Id;
		if (first >= "0".code && first <= "9".code) return NumberValue;
		if (HxonScan.wordCharacter(first))
			return previous != null && previous.kind == NumberValue && previous.end == at ? Unit : Declaration;
		return Symbol;
	}

	/** Settles what the word, ID or text at `at` is from the tokens around it and the block it is in. */
	function classify(significant:Array<HxonCodeToken>, at:Int, block:Null<HxonSourceBlock>):Void {
		final token = significant[at];
		final previous = at > 0 ? significant[at - 1] : null;
		final next = at + 1 < significant.length ? significant[at + 1] : null;
		final third = at + 2 < significant.length ? significant[at + 2].text : "";
		switch token.kind {
			case Declaration:
				if (next?.text == "=") {
					token.become(Field);
				}
				else if (next?.text == "." && third.startsWith("id_")) {
					markPath(significant, at, third.removePrefix("id_"));
				}
				else if (token.text == "let" && next?.kind == Declaration && third == "="
					&& !expectsValue(previous)) {
					// `let name = expr`: keep `let` as a Declaration.
				}
				else if (token.text != "defaults" && token.text != "import" && next?.kind != StringValue
					&& next?.kind != Id && next?.text != "{") {
					token.become(Symbol);
				}
			// After a block's kind or label it is the block's own ID, anywhere else a value that refers to a block.
			case Id:
				if (previous?.kind != Declaration && previous?.kind != StringValue)
					refer(token, token.text.removePrefix("#"));
			case StringValue:
				final field = valueField(significant, at);
				if (field != null && block != null && isReferenceField(block.header.text, field))
					refer(token, quoted(token.text));
			default:
		}
	}

	static function expectsValue(previous:Null<HxonCodeToken>):Bool {
		if (previous == null) return false;
		if (previous.text == "else" || previous.text == "in") return true;
		return previous.kind == Symbol && switch previous.text {
			case "{" | "}" | ")" | "]": false;
			default: true;
		};
	}

	static function refer(token:HxonCodeToken, target:String):Void
		if (target != "") token.become(Reference, target);

	/** Marks a `kind.id_ID.field` path, from its first word to its last, as a reference to the block `target`. */
	static function markPath(significant:Array<HxonCodeToken>, from:Int, target:String):Void {
		var at = from;
		while (at < significant.length) {
			refer(significant[at], target);
			if (at + 2 >= significant.length || significant[at + 1].text != ".") break;
			refer(significant[at + 1], target);
			at += 2;
		}
	}

	/** The block whose body the `{` at `at` opens, or null for a record, which follows an operator or an assignment. */
	static function openBlock(significant:Array<HxonCodeToken>, at:Int, parent:Null<HxonSourceBlock>,
			end:Int):Null<HxonSourceBlock> {
		var before = at - 1;
		final id = before >= 0 && significant[before].kind == Id ? significant[before--] : null;
		var label = "";
		while (before >= 0 && significant[before].kind == StringValue) label = quoted(significant[before--].text);
		if (before < 0 || significant[before].kind != Declaration) return null;
		return new HxonSourceBlock(significant[before], parent, significant[at].start, end, label, id);
	}

	static function quoted(value:String):String
		return switch Json.parse(value) {
			case Ok(Text(text)): text;
			default: "";
		}

	function isReferenceField(kind:String, field:String):Bool {
		final rule = schema?.fieldRule(kind, field);
		return rule != null && Schema.referenceKind(rule.type) != null;
	}

	/** The field that the text at `at` is the value of, or an item in the list of; null for any other text. */
	static function valueField(significant:Array<HxonCodeToken>, at:Int):Null<String> {
		var i = at - 1;
		if (i >= 0 && (significant[i].text == "[" || significant[i].text == ",")) {
			var depth = 0;
			while (i >= 0) {
				final text = significant[i].text;
				if (text == "]" || text == ")" || text == "}") depth++;
				else if (text == "[" || text == "(" || text == "{") {
					if (depth == 0) break;
					depth--;
				}
				i--;
			}
			if (i < 0 || significant[i].text != "[") return null;
			i--;
		}
		return i > 0 && significant[i].text == "=" && significant[i - 1].kind == Field ? significant[i - 1].text : null;
	}

	/** The first block with the ID `id`, given without `#`, or null. */
	public function definition(id:String):Null<HxonSourceBlock>
		return definitions.get(id);

	/** The innermost block that the codepoint `offset` is in, its header included, or null. */
	public function blockAt(offset:Int):Null<HxonSourceBlock> {
		var low = 0;
		var high = blocks.length;
		while (low < high) {
			final middle = (low + high) >> 1;
			if (blocks[middle].header.start <= offset) low = middle + 1;
			else high = middle;
		}
		var block = low == 0 ? null : blocks[low - 1];
		while (block != null && offset >= block.end) block = block.parent;
		return block;
	}

	/** The token that covers the codepoint `offset`, or null in the space between two. */
	public function tokenAt(offset:Int):Null<HxonCodeToken> {
		final i = firstTokenEndingAfter(offset);
		return i < tokens.length && tokens[i].start <= offset ? tokens[i] : null;
	}

	/** The tokens that have a codepoint from `start` up to `end`, in order. */
	public function tokensIn(start:Int, end:Int):Array<HxonCodeToken> {
		final found:Array<HxonCodeToken> = [];
		var i = firstTokenEndingAfter(start);
		while (i < tokens.length && tokens[i].start < end) found.push(tokens[i++]);
		return found;
	}

	function firstTokenEndingAfter(offset:Int):Int {
		var low = 0;
		var high = tokens.length;
		while (low < high) {
			final middle = (low + high) >> 1;
			if (tokens[middle].end <= offset) low = middle + 1;
			else high = middle;
		}
		return low;
	}

	/** The UTF-8 byte offset in `text` of its codepoint `offset`, within the text. */
	public static function toByteOffset(text:String, offset:Int):Int
		return bytesBefore(Bytes.ofString(text), offset);

	/** The codepoint offset in `text` of its UTF-8 byte `offset`, within the text. */
	public static function toCodepointOffset(text:String, offset:Int):Int {
		final bytes = Bytes.ofString(text);
		var count = 0;
		for (i in 0...offset.clamp(0, bytes.length)) {
			if (startsCodepoint(bytes.get(i))) count++;
		}
		return count;
	}

	/** The codepoints of `text` from `start` up to `end`. */
	public static function slice(text:String, start:Int, end:Int):String {
		final bytes = Bytes.ofString(text);
		final from = bytesBefore(bytes, start);
		return bytes.getString(from, bytesBefore(bytes, end) - from);
	}

	static function bytesBefore(bytes:Bytes, offset:Int):Int {
		if (offset <= 0) return 0;
		var count = 0;
		for (i in 0...bytes.length) {
			if (startsCodepoint(bytes.get(i)) && count++ == offset) return i;
		}
		return bytes.length;
	}

	/** Whether a UTF-8 `byte` starts a codepoint, rather than continuing one. */
	static inline function startsCodepoint(byte:Int):Bool
		return (byte & 192) != 128;
}
