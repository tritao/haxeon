package std.schema;

import std.bytes.Bytes;
import std.document.Block;
import std.document.Document;
import std.document.Field;
import std.document.ImportResolver;
import std.document.Problem;
import std.document.SourceFile;
import std.document.SourceRange;
import std.document.SourceRange.SourcePosition;
import std.document.StructureEdit;
import std.expression.Context;
import std.json.Json;
import std.schema.Schema.FieldRule;
import std.text.StringBuilder;

/** Category of a completion item offered by `HxonAssist`. */
enum HxonCompletionKind {
	Block;
	Field;
	Value;
	Reference;
}

/** Diagnostic severity reported by `HxonAssist.diagnose`. */
enum HxonDiagnosticSeverity {
	Error;
	Warning;
}

/** A half-open UTF-8 byte range paired with 1-based line and Unicode code-point column positions. */
struct HxonSpan {
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final endLine:Int;
	public final endColumn:Int;
}

/** One completion candidate at a cursor position. */
struct HxonCompletionItem {
	public final label:String;
	public final insertText:String;
	public final kind:HxonCompletionKind;
	public final detail:Null<String>;
	public final doc:Null<String>;
	public final replaceStart:Int;
	public final replaceEnd:Int;
}

/** Structured hover information for a block, field, `#id`, or `#id.field`. */
struct HxonHover {
	public final title:String;
	public final detail:Null<String>;
	public final doc:String;
	public final range:HxonSpan;
}

/** Go-to-definition target for an `import`, `#id`, or `#id.field`. */
struct HxonDefinition {
	public final file:String;
	public final imported:Bool;
	public final line:Int;
	public final column:Int;
	public final endLine:Int;
	public final endColumn:Int;
	public final start:Int;
	public final end:Int;
	public final blockId:Null<String>;
}

/** One parse, schema, or unresolved-reference diagnostic. */
struct HxonDiagnostic {
	public final file:String;
	public final message:String;
	public final line:Int;
	public final column:Int;
	public final endLine:Int;
	public final endColumn:Int;
	public final start:Int;
	public final end:Int;
	public final severity:HxonDiagnosticSeverity;
}

/** Renameable `#id` target under the cursor (`prepareRename`). */
struct HxonRenameTarget {
	/** Block ID without the leading `#`. */
	public final id:String;
	/** Span of the ID text excluding the leading `#`. */
	public final range:HxonSpan;
	/** Span of the `#id` token including the leading `#`. */
	public final fullRange:HxonSpan;
}

/** One byte-range text replacement produced by `rename`. */
struct HxonRenameEdit {
	public final file:String;
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final endLine:Int;
	public final endColumn:Int;
	public final newText:String;
}

/** Summary of a block in an HXON source for outlines, breadcrumbs, and reverse lookup. */
struct HxonCodeBlock {
	public final file:String;
	public final kind:String;
	public final labels:Array<String>;
	public final id:Null<String>;
	public final path:String;
	public final depth:Int;
	public final start:Int;
	public final end:Int;
	public final line:Int;
	public final column:Int;
	public final endLine:Int;
	public final endColumn:Int;
}

/** The `#id` under the cursor, as a reference value or in a block's header. */
typedef HxonIdentity = {
	final id:String;
	final range:SourceRange;
}

/** The `#id.field` path under the cursor when the cursor is on the field segment(s) after `#id.`. */
typedef HxonReferencePath = {
	final id:String;
	final field:String;
	final fieldRange:SourceRange;
	final fullRange:SourceRange;
}

/** A scanned file paired with its logical path, used for cross-file completion on incomplete drafts. */
typedef HxonScanPart = {
	final path:String;
	final scan:HxonScan;
}

/** Token classification used by `HxonScan`. */
enum HxonTokenType {
	Word;
	Number;
	Text;
	Identity;
	Mark;
}

/** One scanned token in UTF-8 byte coordinates. */
typedef HxonToken = {
	final type:HxonTokenType;
	final start:Int;
	final end:Int;
	final text:String;
}

/** A block header discovered by `HxonScan`, even when the file does not fully parse. */
typedef HxonScannedHeader = {
	final kind:String;
	final label:Null<String>;
	final labels:Array<String>;
	final id:Null<String>;
	final depth:Int;
	final start:Int;
	var end:Int;
}

/** A block, record, or bracket open at a cursor position during token scanning. */
class HxonFrame {
	/** The block's kind, or null for the file root, a record, or a bracket. */
	public final kind:Null<String>;
	public final id:Null<String>;
	public final defaults:Bool;
	/** What opened a record or bracket (`{`, `[`, `(`), or `""` for a block or the file root. */
	public final bracket:String;
	/** The field names set anywhere inside this block, before and after the cursor. */
	public final fields:Array<String> = [];
	/** The field whose value was read most recently before the cursor. */
	public var field:Null<String> = null;
	/** Whether the kind of a nested block was read, before its opening brace. */
	public var header:Bool = false;
	internal final headerIndex:Int;

	public function new(kind:Null<String>, defaults:Bool, bracket:String, ?id:String, headerIndex:Int = -1) {
		this.kind = kind;
		this.id = id;
		this.defaults = defaults;
		this.bracket = bracket;
		this.headerIndex = headerIndex;
	}
}

/** Syntactic context at a cursor offset inside an HXON source. */
enum HxonPlace {
	/** Where a field assignment or child block of `frame` starts. */
	Item(frame:HxonFrame);
	/** Right after the `defaults` keyword. */
	Defaults;
	/** Where a value starts, for field `name` of block `kind` (or open expression when null). */
	Value(kind:Null<String>, name:Null<String>);
	/** Right after `#id.` in an expression, completing fields of the referenced block. */
	ReferenceField(id:String);
	Nowhere;
}

/** Cursor analysis result returned by `HxonScan.at`. */
typedef HxonCursor = {
	final place:HxonPlace;
	/** The word, string, or `#id` being typed, which a completion replaces. */
	final token:Null<HxonToken>;
	/** Whether an `=` immediately follows the cursor token. */
	final assigned:Bool;
}

/**
 * Fault-tolerant token scanner for HXON text that need not parse.
 *
 * Extracts block headers, top-level roots, `import "..."` directives, authored block fields,
 * and cursor context (`at(offset)`) without requiring a valid syntax tree.
 */
class HxonScan {
	final bytes:Bytes;
	final tokens:Array<HxonToken> = [];
	final comments:Array<{start:Int, end:Int}> = [];

	/** The kinds of the blocks at the top level. */
	public final roots:Array<String> = [];

	/** Every block header scanned in source order, with best-effort byte spans. */
	public final headers:Array<HxonScannedHeader> = [];

	/** `import "..."` directives scanned directly from tokens, even while the file does not parse. */
	public final imports:Array<{target:String, start:Int, end:Int}> = [];

	/** Field names authored inside blocks with an `#id`, keyed by block ID. */
	public final blockFields:Map<String, Array<String>> = [];

	public function new(source:String) {
		this.bytes = Bytes.ofString(source);
		tokenize();
		walk(-1);
	}

	/** Whether `code` may appear in a `#id` (letters, digits, `_`, or `-`). */
	public static function idCharacter(code:Int):Bool
		return wordCharacter(code) || code == "-".code;

	/** Whether `code` may appear in a word/identifier (letters, digits, or `_`). */
	public static function wordCharacter(code:Int):Bool
		return (code >= "a".code && code <= "z".code) || (code >= "A".code && code <= "Z".code) || digit(code)
			|| code == "_".code;

	static function digit(code:Int):Bool
		return code >= "0".code && code <= "9".code;

	function tokenize():Void {
		var at = 0;
		final length = bytes.length;
		function peek(offset:Int):Int return offset < length ? bytes.get(offset) : -1;
		while (at < length) {
			final start = at;
			final code = bytes.get(at++);
			var type = Mark;
			if (code <= 32) continue;
			if (code == "/".code && peek(at) == "/".code) {
				while (at < length && bytes.get(at) != "\n".code) at++;
				comments.push({start: start, end: at});
				continue;
			}
			if (code == "/".code && peek(at) == "*".code) {
				at++;
				while (at < length && !(bytes.get(at) == "*".code && peek(at + 1) == "/".code)) at++;
				final closed = at < length;
				at = closed ? at + 2 : length;
				comments.push({start: start, end: closed ? at - 1 : at});
				continue;
			}
			if (code == "\"".code) {
				type = Text;
				while (at < length && bytes.get(at) != "\n".code && bytes.get(at) != "\r".code) {
					final next = bytes.get(at++);
					if (next == "\\".code && at < length && bytes.get(at) != "\n".code) at++;
					else if (next == "\"".code) break;
				}
			} else if (code == "#".code) {
				type = Identity;
				while (at < length && idCharacter(bytes.get(at))) at++;
			} else if (wordCharacter(code)) {
				type = digit(code) ? Number : Word;
				while (at < length && wordCharacter(bytes.get(at))) at++;
			} else if ((peek(at) == "=".code
				&& (code == "=".code || code == "!".code || code == "<".code || code == ">".code))
				|| ((code == "&".code || code == "|".code) && peek(at) == code)) {
				at++;
			}
			tokens.push({type: type, start: start, end: at, text: bytes.getString(start, at - start)});
		}
	}

	function mark(index:Int, text:String):Bool
		return index >= 0 && index < tokens.length && tokens[index].type == Mark && tokens[index].text == text;

	/** Whether the token before `index` expects a value operand after it. */
	function operand(index:Int):Bool {
		if (index == 0) return false;
		final before = tokens[index - 1];
		return before.type == Word
			? (before.text == "else" || before.text == "in") : before.type == Mark && switch before.text {
				case "{" | "}" | ")" | "]": false;
				default: true;
			}
	}

	/** Analyze cursor context at UTF-8 byte `offset`. */
	public function at(offset:Int):HxonCursor {
		var index = 0;
		while (index < tokens.length && tokens[index].end < offset) index++;
		final under = index < tokens.length ? tokens[index] : null;
		final token = under != null && under.start < offset && under.type != Mark ? under : null;
		if (token == null && under != null && under.start < offset) index++;
		var cursor:HxonPlace = Nowhere;
		final idle = comments.exists(comment -> comment.start < offset && offset <= comment.end)
			|| (token != null
			&& (token.type == Number
			|| (token.type == Text && token.end == offset && token.end - token.start > 1
			&& token.text.endsWith("\""))));
		if (!idle) cursor = place(index, walk(index), token);
		return {
			place: cursor,
			token: idle ? null : token,
			assigned: mark(token == null ? index : index + 1, "=")
		};
	}

	function place(index:Int, stack:Array<HxonFrame>, token:Null<HxonToken>):HxonPlace {
		final top = stack[stack.length - 1];
		final value = operand(index);
		final typed = token?.type;
		if (!top.header && typed != Text && typed != Identity && mark(index - 1, ".") && index >= 2
			&& tokens[index - 2].type == Identity) {
			return ReferenceField(tokens[index - 2].text.removePrefix("#"));
		}
		if (top.bracket != "") {
			if (!value && !mark(index - 1, "[") && !mark(index - 1, "(")) return Nowhere;
			var depth = stack.length - 1;
			while (stack[depth].bracket == "[") depth--;
			final owner = stack[depth];
			if (top.bracket == "{" && mark(index - 1, ",")) return Nowhere;
			return owner.bracket == "" ? Value(owner.kind, owner.field) : Value(null, null);
		}
		if (value) {
			final own = mark(index - 1, "=") || (index > 0 && tokens[index - 1].text == "else");
			return own ? Value(top.kind, top.field) : Value(null, null);
		}
		if (top.header) {
			return index > 0 && tokens[index - 1].text == "defaults" && typed != Text && typed != Identity
				? Defaults : Nowhere;
		}
		return typed == Text || typed == Identity ? Nowhere : Item(top);
	}

	static function decodeString(literal:String):Null<String> {
		if (literal == "\"" || !literal.startsWith("\"") || !literal.endsWith("\"")) return null;
		return switch Json.parse(literal) {
			case Ok(value): value.asText();
			case Err(_): null;
		}
	}

	function walk(stop:Int):Array<HxonFrame> {
		final stack = [new HxonFrame(null, false, "")];
		var found = stack;
		for (index in 0...tokens.length) {
			if (index == stop) found = stack.copy();
			final token = tokens[index];
			final top = stack[stack.length - 1];
			final after = stop >= 0 && index >= stop;
			switch token.type {
				case Word if (top.bracket == "" && !after):
					if (stop < 0 && token.text == "import" && !operand(index) && index + 1 < tokens.length
						&& tokens[index + 1].type == Text) {
						final nextToken = index + 2 < tokens.length ? tokens[index + 2] : null;
						if (nextToken == null
							|| (nextToken.type != Text && nextToken.type != Identity
							&& !(nextToken.type == Mark && nextToken.text == "{"))) {
							final target = decodeString(tokens[index + 1].text);
							if (target != null && target != "")
								imports.push({target: target, start: token.start, end: tokens[index + 1].end});
						}
					}
					top.header = token.text != "else" && token.text != "in" && token.text != "let" && !operand(index);
				case Mark:
					switch token.text {
						case "{":
							final block = opened(index, top);
							if (!after) top.header = false;
							var headerIdx = -1;
							if (block != null && stop < 0) {
								headerIdx = headers.length;
								headers.push({
									kind: block.kind,
									label: block.label,
									labels: block.labels,
									id: block.id,
									depth: stack.length - 1,
									start: block.start,
									end: bytes.length
								});
								if (stack.length == 1) roots.push(block.kind);
							}
							stack.push(block == null ? new HxonFrame(null, false, "{")
								: new HxonFrame(block.kind, block.defaults, "", block.id, headerIdx));
						case "[" | "(":
							stack.push(new HxonFrame(null, false, token.text));
						case "]" | ")":
							if (top.bracket == "[" || top.bracket == "(") stack.pop();
						case "}":
							while (stack.length > 1
								&& (stack[stack.length - 1].bracket == "["
								|| stack[stack.length - 1].bracket == "(")) {
								stack.pop();
							}
							if (stack.length > 1) {
								final closed = stack.pop();
								if (stop < 0 && closed != null && closed.headerIndex >= 0)
									headers[closed.headerIndex].end = token.end;
							}
						case "=" if (top.bracket == "" && index > 0 && tokens[index - 1].type == Word):
							final isLet = index >= 2 && tokens[index - 2].type == Word
								&& tokens[index - 2].text == "let" && !operand(index - 2);
							final name = tokens[index - 1].text;
							if (!isLet) {
								top.fields.push(name);
								if (stop < 0 && top.id != null) {
									var list = blockFields.get(top.id);
									if (list == null) {
										list = [];
										blockFields.set(top.id, list);
									}
									if (!list.contains(name)) list.push(name);
								}
							}
							if (!after) {
								top.field = isLet ? null : name;
								top.header = false;
							}
						default:
					}
				default:
			}
		}
		if (stop >= tokens.length) found = stack;
		return found;
	}

	function opened(index:Int, top:HxonFrame):Null<{
		kind:String,
		label:Null<String>,
		labels:Array<String>,
		id:Null<String>,
		defaults:Bool,
		start:Int
	}> {
		if (top.bracket != "") return null;
		var at = index - 1;
		var id:Null<String> = null;
		var label:Null<String> = null;
		final rawLabels:Array<String> = [];
		if (at >= 0 && tokens[at].type == Identity) id = tokens[at--].text.removePrefix("#");
		while (at >= 0 && tokens[at].type == Text) {
			final raw = tokens[at--].text;
			label = raw;
			rawLabels.push(decodeString(raw) ?? raw);
		}
		if (at < 0 || tokens[at].type != Word || tokens[at].text == "else" || operand(at)) return null;
		rawLabels.reverse();
		return {
			kind: tokens[at].text,
			label: label,
			labels: rawLabels,
			id: id,
			defaults: at == index - 1 && at > 0 && tokens[at - 1].text == "defaults" && !operand(at - 1),
			start: tokens[at].start
		};
	}
}

/**
 * Pure, Wasm-safe in-process HXON language intelligence: completion, hover, go-to-definition,
 * diagnostics, `#id` rename, block indexing, and fault-tolerant token scanning.
 *
 * All functions work purely on `source:String`, optional `Schema`, and optional `ImportResolver`
 * callbacks without filesystem or LSP dependencies.
 */
class HxonAssist {
	/** Maximum fields rendered in a block hover summary. */
	public static inline final SUMMARY_FIELDS = 8;

	static inline final MAX_IMPORT_DEPTH = 64;

	// ---- Coordinates & Scanning ----

	/** Scan `source` into a reusable fault-tolerant `HxonScan`. */
	public static function scan(source:String):HxonScan return new HxonScan(source);

	/** Convert a 1-based `(line, column)` (Unicode code-point column) to a UTF-8 byte offset in `source`. */
	public static function offsetAt(source:String, line:Int, column:Int):Int
		return offsetAtBytes(Bytes.ofString(source), line, column);

	/** Convert a UTF-8 byte `offset` in `source` to a 1-based `(line, column)` `SourcePosition`. */
	public static function positionAt(source:String, offset:Int):SourcePosition
		return positionAtBytes(Bytes.ofString(source), offset);

	/** Build an `HxonSpan` from half-open UTF-8 byte offsets in `source`. */
	public static function spanAt(source:String, start:Int, end:Int):HxonSpan
		return spanAtBytes(Bytes.ofString(source), start, end);

	/** Build an `HxonSpan` from a `std.document.SourceRange`. */
	public static function spanOfRange(range:SourceRange):HxonSpan {
		final from = range.from();
		final to = range.to();
		return new HxonSpan(range.start, range.end, from.line, from.column, to.line, to.column);
	}

	/** Format a `source` string into canonical HXON layout. */
	public static function format(source:String):Result<String, String> {
		return switch Document.parse(source).andThen(parsed -> parsed.format()) {
			case Ok(next): Ok(next.source);
			case Err(problem): Err(problem.describe(source));
		}
	}

	// ---- High-Level In-Process API ----

	/**
	 * Compute completion items at UTF-8 byte `offset` in `source`.
	 *
	 * Works on incomplete or syntactically broken drafts, resolves recursive `import`s via
	 * `resolveImport`, filters `#id` references by schema `@:Reference(kind)`, and offers
	 * `#id.field` properties with both schema-backed and schema-less fallback.
	 */
	public static function complete(source:String, offset:Int, ?schema:Schema, ?resolveImport:ImportResolver,
			?sourcePath:String):Array<HxonCompletionItem> {
		final mainPath = sourcePath ?? "";
		final mainScan = new HxonScan(source);
		final parts = collectParts(mainPath, mainScan, resolveImport);
		final parsed = parseBestEffort(source, resolveImport, mainPath).document;
		return completeScanned(mainScan, offset, schema, parts, parsed);
	}

	/** Compute completion items at 1-based `(line, column)` in `source`. */
	public static function completeAt(source:String, line:Int, column:Int, ?schema:Schema,
			?resolveImport:ImportResolver, ?sourcePath:String):Array<HxonCompletionItem>
		return complete(source, offsetAt(source, line, column), schema, resolveImport, sourcePath);

	/** Compute hover details at UTF-8 byte `offset` in `source`. */
	public static function hover(source:String, offset:Int, ?schema:Schema, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonHover> {
		final mainPath = sourcePath ?? "";
		final parsed = parseBestEffort(source, resolveImport, mainPath);
		final doc = parsed.document;
		if (doc == null || doc.files.length == 0) return null;
		return hoverInDocument(doc, doc.files[0], offset, schema, null, null, mainPath);
	}

	/** Compute hover details at 1-based `(line, column)` in `source`. */
	public static function hoverAt(source:String, line:Int, column:Int, ?schema:Schema, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonHover>
		return hover(source, offsetAt(source, line, column), schema, resolveImport, sourcePath);

	/** Resolve go-to-definition at UTF-8 byte `offset` (`import`, `#id`, or `#id.field`). */
	public static function definition(source:String, offset:Int, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonDefinition> {
		final mainPath = sourcePath ?? "";
		final parsed = parseBestEffort(source, resolveImport, mainPath);
		final doc = parsed.document;
		if (doc != null && doc.files.length > 0) {
			final found = definitionInDocument(doc, doc.files[0], offset, mainPath);
			if (found != null) return found;
		}
		final imp = importAtOffset(source, offset, doc, null, mainPath);
		if (imp == null) return null;
		if (resolveImport != null && resolveImport(imp.path).isErr()) return null;
		return new HxonDefinition(imp.path, true, 1, 1, 1, 1, 0, 0, null);
	}

	/** Resolve go-to-definition at 1-based `(line, column)` (`import`, `#id`, or `#id.field`). */
	public static function definitionAt(source:String, line:Int, column:Int, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonDefinition>
		return definition(source, offsetAt(source, line, column), resolveImport, sourcePath);

	/** Diagnose parse errors, schema violations, or unresolved `#id` references across `source` and its imports. */
	public static function diagnose(source:String, ?schema:Schema, ?resolveImport:ImportResolver, ?sourcePath:String,
			?context:Context, isSchemaDocument:Bool = false):Array<HxonDiagnostic> {
		final mainPath = sourcePath ?? "";
		final parsed = resolveImport != null ? Document.parseWithImports(source, resolveImport, mainPath)
			: Document.parse(source);
		return switch parsed {
			case Err(problem): [problemToDiagnostic(problem, source, Error, mainPath)];
			case Ok(doc): diagnoseDocument(doc, schema, context, isSchemaDocument, mainPath);
		}
	}

	/** Check whether the cursor at `offset` is on a renameable `#id`. */
	public static function prepareRename(source:String, offset:Int, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonRenameTarget> {
		final mainPath = sourcePath ?? "";
		final doc = parseBestEffort(source, resolveImport, mainPath).document;
		if (doc == null || doc.files.length == 0) return null;
		return prepareRenameInDocument(doc, doc.files[0], offset);
	}

	/** Rename the `#id` under `offset` across `source` and its imported files. */
	public static function rename(source:String, offset:Int, newName:String, ?resolveImport:ImportResolver,
			?sourcePath:String):Result<Array<HxonRenameEdit>, String> {
		final mainPath = sourcePath ?? "";
		final parsed = resolveImport != null ? Document.parseWithImports(source, resolveImport, mainPath)
			: Document.parse(source);
		final doc = switch parsed {
			case Ok(value): value;
			case Err(problem): return Err(problem.describe(source));
		}
		if (doc.files.length == 0) return Err("There is no block ID to rename here");
		final identity = identityAt(doc, doc.files[0], offset);
		if (identity == null || doc.byId(identity.id) == null) return Err("There is no block ID to rename here");
		return renameInDocument(doc, identity.id, newName, mainPath);
	}

	/** List block summaries in `source` (pre-order). Falls back to token scanning on incomplete drafts. */
	public static function blocks(source:String, ?resolveImport:ImportResolver, ?sourcePath:String,
			includeImported:Bool = false):Array<HxonCodeBlock> {
		final mainPath = sourcePath ?? "";
		final parsed = parseBestEffort(source, resolveImport, mainPath).document;
		if (parsed != null && parsed.files.length > 0) {
			final mainFile = parsed.files[0];
			final out:Array<HxonCodeBlock> = [];
			function visit(node:Block, depth:Int):Void {
				if (includeImported || node.file == mainFile) {
					final range = node.range();
					final from = range.from();
					final to = range.to();
					final filePath = node.file.path == "" ? mainPath : node.file.path;
					out.push(new HxonCodeBlock(filePath, node.kind, node.labels.copy(), node.id,
						HxonPath.blockPath(node), depth, range.start, range.end, from.line, from.column, to.line,
						to.column));
				}
				for (child in node.children) visit(child, depth + 1);
			}
			for (root in parsed.roots) visit(root, 0);
			return out;
		}
		final scanned = new HxonScan(source);
		final bytes = Bytes.ofString(source);
		final out:Array<HxonCodeBlock> = [];
		for (hdr in scanned.headers) {
			final from = positionAtBytes(bytes, hdr.start);
			final to = positionAtBytes(bytes, hdr.end);
			final key = hdr.labels.length > 0 ? hdr.labels[0] : (hdr.id ?? hdr.kind);
			out.push(new HxonCodeBlock(mainPath, hdr.kind, hdr.labels.copy(), hdr.id,
				hdr.kind + "." + HxonPath.slug(key), hdr.depth, hdr.start, hdr.end, from.line, from.column, to.line,
				to.column));
		}
		return out;
	}

	/** Return the innermost block covering UTF-8 byte `offset` in `source`, or null if outside all blocks. */
	public static function blockAtOffset(source:String, offset:Int, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonCodeBlock> {
		var best:Null<HxonCodeBlock> = null;
		for (block in blocks(source, resolveImport, sourcePath, false)) {
			if (touches(offset, block.start, block.end)) {
				if (best == null || block.depth >= best.depth) best = block;
			}
		}
		return best;
	}

	/** Return the innermost block covering 1-based `line` in `source`, or null if outside all blocks. */
	public static function blockAtLine(source:String, line:Int, ?resolveImport:ImportResolver,
			?sourcePath:String):Null<HxonCodeBlock> {
		var best:Null<HxonCodeBlock> = null;
		for (block in blocks(source, resolveImport, sourcePath, false)) {
			if (block.line <= line && line <= block.endLine) {
				if (best == null || block.depth >= best.depth) best = block;
			}
		}
		return best;
	}

	// ---- Document-Level Building Blocks (shared with LSP and workspace hosts) ----

	/** Whether `offset` is inside or immediately at the end of `[start, end]`. */
	public static inline function touches(offset:Int, start:Int, end:Int):Bool
		return start <= offset && offset <= end;

	/** Every block in `document` in breadth-first order. */
	public static function documentBlocks(document:Document):Array<Block> {
		final all = document.roots.copy();
		var next = 0;
		while (next < all.length) {
			for (child in all[next++].children) all.push(child);
		}
		return all;
	}

	/** Every `defaults KIND { }` block in `document`. */
	public static function defaultBlocks(document:Document):Array<Block> {
		final all:Array<Block> = [];
		for (source in document.files) {
			for (rule in source.defaultBlocks()) all.push(rule);
		}
		for (block in documentBlocks(document)) {
			for (rule in block.defaults) all.push(rule);
		}
		return all;
	}

	/** Find the `#id` reference or block header ID covering `offset` in `sourceFile`. */
	public static function identityAt(document:Document, sourceFile:SourceFile, offset:Int):Null<HxonIdentity> {
		final used = document.references.find(reference -> reference.file == sourceFile
			&& touches(offset, reference.start, reference.end));
		if (used != null) return {id: used.id, range: new SourceRange(sourceFile, used.start, used.end)};
		for (block in documentBlocks(document)) {
			final id = block.id;
			final range = block.idRange();
			if (id != null && range != null && block.file == sourceFile && touches(offset, range.start, range.end))
				return {id: id, range: range};
		}
		return null;
	}

	/** Find the `#id.field` path covering `offset` in `sourceFile` when `offset` is on the field segment(s). */
	public static function referencePathAt(document:Document, sourceFile:SourceFile,
			offset:Int):Null<HxonReferencePath> {
		if (document.references.length == 0) return null;
		final bytes = Bytes.ofString(sourceFile.text);
		final length = bytes.length;
		for (reference in document.references) {
			if (reference.file != sourceFile) continue;
			var at = reference.end;
			while (at < length && bytes.get(at) <= 32) at++;
			if (at >= length || bytes.get(at) != ".".code) continue;
			at++;
			while (at < length && bytes.get(at) <= 32) at++;
			final fieldStart = at;
			while (at < length && HxonScan.wordCharacter(bytes.get(at))) at++;
			if (at == fieldStart) continue;
			final fieldEnd = at;
			var pathEnd = fieldEnd;
			while (true) {
				var next = pathEnd;
				while (next < length && bytes.get(next) <= 32) next++;
				if (next >= length || bytes.get(next) != ".".code) break;
				next++;
				while (next < length && bytes.get(next) <= 32) next++;
				final segStart = next;
				while (next < length && HxonScan.wordCharacter(bytes.get(next))) next++;
				if (next == segStart) break;
				pathEnd = next;
			}
			if (touches(offset, fieldStart, pathEnd)) {
				return {
					id: reference.id,
					field: bytes.getString(fieldStart, fieldEnd - fieldStart),
					fieldRange: new SourceRange(sourceFile, fieldStart, fieldEnd),
					fullRange: new SourceRange(sourceFile, reference.start, pathEnd)
				};
			}
		}
		return null;
	}

	/** Find an `import "..."` directive covering `offset`, using either a parsed `Document` or an `HxonScan`. */
	public static function importAtOffset(source:String, offset:Int, ?parsed:Document, ?scan:HxonScan,
			sourcePath:String = ""):Null<{
				target:String,
				path:String,
				start:Int,
				end:Int
			}> {
		if (parsed != null) {
			for (directive in parsed.imports) {
				if (touches(offset, directive.start, directive.end)) {
					return {
						target: directive.target,
						path: resolveImportPath(sourcePath, directive.target),
						start: directive.start,
						end: directive.end
					};
				}
			}
			return null;
		}
		final scanner = scan ?? new HxonScan(source);
		for (directive in scanner.imports) {
			if (touches(offset, directive.start, directive.end)) {
				return {
					target: directive.target,
					path: resolveImportPath(sourcePath, directive.target),
					start: directive.start,
					end: directive.end
				};
			}
		}
		return null;
	}

	/** Resolve go-to-definition for `#id` or `#id.field` inside a parsed `Document`. */
	public static function definitionInDocument(document:Document, sourceFile:SourceFile, offset:Int,
			mainPath:String = ""):Null<HxonDefinition> {
		final identity = identityAt(document, sourceFile, offset);
		if (identity != null) {
			final target = document.byId(identity.id);
			final range = target?.idRange();
			if (range != null) return definitionOfRange(range, sourceFile, mainPath, identity.id);
			return null;
		}
		final refPath = referencePathAt(document, sourceFile, offset);
		if (refPath == null) return null;
		final owner = document.byId(refPath.id);
		if (owner == null) return null;
		final ownField = owner.field(refPath.field);
		final sharedField = ownField == null ? owner.inherited(refPath.field) : null;
		final targetRange:Null<SourceRange> = ownField != null ? ownField.range()
			: (sharedField != null ? sharedField.range() : owner.idRange());
		return targetRange == null ? null : definitionOfRange(targetRange, sourceFile, mainPath, refPath.id);
	}

	/** Compute hover details inside a parsed `Document` for `sourceFile` at `offset`. */
	public static function hoverInDocument(document:Document, sourceFile:SourceFile, offset:Int, ?schema:Schema,
			?schemaDoc:Document, ?formatPath:(path:String) -> String, mainPath:String = ""):Null<HxonHover> {
		function placeOf(range:SourceRange):String {
			final raw = range.file.path == "" ? mainPath : range.file.path;
			final display = formatPath != null ? formatPath(raw) : raw;
			final at = range.from();
			return display == "" ? '${at.line}:${at.column}' : '$display:${at.line}:${at.column}';
		}

		final identity = identityAt(document, sourceFile, offset);
		if (identity != null) {
			final target = document.byId(identity.id);
			if (target == null) return null;
			final loc = placeOf(target.range());
			return new HxonHover(header(target), loc, summary(target, loc), spanOfRange(identity.range));
		}

		final refPath = referencePathAt(document, sourceFile, offset);
		if (refPath != null) {
			final target = document.byId(refPath.id);
			if (target == null) return null;
			final rule = schema?.fieldRule(target.kind, refPath.field);
			final detail = rule == null ? null : fieldDetail(rule);
			final own = target.field(refPath.field);
			if (own != null) {
				final doc = fieldText(schema, schemaDoc, target.kind, own) + "\n\n"
					+ origin(schema, schemaDoc, target, own, placeOf);
				return new HxonHover('${own.name} = ${oneLine(own.text())}', detail, doc,
					spanOfRange(refPath.fullRange));
			}
			final shared = target.inherited(refPath.field);
			if (shared != null) {
				final ruleDoc = ruleText(schema, target.kind, refPath.field, schemaDoc);
				final doc = code('${refPath.field} = ${oneLine(shared.text())}')
					+ (ruleDoc == null ? "" : "\n\n" + ruleDoc)
					+ '\n\nInherited from `defaults ${target.kind}` at ${placeOf(shared.range())}.';
				return new HxonHover('${refPath.field} = ${oneLine(shared.text())}', detail, doc,
					spanOfRange(refPath.fullRange));
			}
			final ruleDoc = ruleText(schema, target.kind, refPath.field, schemaDoc);
			if (ruleDoc != null) {
				final doc = code('#${refPath.id}.${refPath.field}') + "\n\n" + ruleDoc
					+ '\n\nFrom `${header(target)}` at ${placeOf(target.range())}.';
				return new HxonHover('#${refPath.id}.${refPath.field}', detail, doc, spanOfRange(refPath.fullRange));
			}
			return null;
		}

		for (rule in defaultBlocks(document)) {
			final field = rule.file == sourceFile ? fieldAt(rule, offset) : null;
			if (field != null) {
				final fieldRule = schema?.fieldRule(rule.kind, field.name);
				final doc = fieldText(schema, schemaDoc, rule.kind, field)
					+ '\n\nThe default of every `${rule.kind}` around it that does not set its own.';
				return new HxonHover('${field.name} = ${oneLine(field.text())}',
					fieldRule == null ? null : fieldDetail(fieldRule), doc, spanOfRange(field.range()));
			}
		}

		for (block in documentBlocks(document)) {
			if (block.file != sourceFile) continue;
			final field = fieldAt(block, offset);
			if (field != null) {
				final fieldRule = schema?.fieldRule(block.kind, field.name);
				final doc = fieldText(schema, schemaDoc, block.kind, field) + "\n\n"
					+ origin(schema, schemaDoc, block, field, placeOf);
				return new HxonHover('${field.name} = ${oneLine(field.text())}',
					fieldRule == null ? null : fieldDetail(fieldRule), doc, spanOfRange(field.range()));
			}
			final kindEnd = block.start + block.kind.byteLength();
			if (touches(offset, block.start, kindEnd)) {
				final span = spanOfRange(new SourceRange(sourceFile, block.start, kindEnd));
				return new HxonHover(header(block), null, effective(schema, schemaDoc, block, placeOf), span);
			}
		}
		return null;
	}

	/**
	 * Compute completions from a pre-scanned `HxonScan`, optional `Schema`, optional imported `parts`,
	 * optional parsed `Document`, and optional top-level `rootKinds` override.
	 */
	public static function completeScanned(scan:HxonScan, offset:Int, ?schema:Schema, ?parts:Array<HxonScanPart>,
			?document:Document, ?rootKinds:Array<String>, ?schemaDoc:Document):Array<HxonCompletionItem> {
		final cursor = scan.at(offset);
		final token = cursor.token;
		final replaceStart = token == null ? offset : token.start;
		final replaceEnd = token == null ? offset : token.end;
		final items:Array<HxonCompletionItem> = [];
		final offered:Map<String, Bool> = [];
		final allParts:Array<HxonScanPart> = parts != null && parts.length > 0 ? parts : [{path: "", scan: scan}];

		function offer(label:String, kind:HxonCompletionKind, insertText:String, ?detail:String,
				?doc:String):Void {
			if (offered.exists(label)) return;
			offered.set(label, true);
			items.push(new HxonCompletionItem(label, insertText, kind, detail, doc, replaceStart, replaceEnd));
		}

		switch cursor.place {
			case Item(frame) if (frame.kind == null):
				if (rootKinds != null) {
					for (kind in rootKinds) offer(kind, Block, kind);
				} else if (schema != null) {
					offer(schema.root, Block, schema.root);
				}
			case Item(frame):
				final kind = frame.kind;
				final rule = schema == null || kind == null ? null : schema.rule(kind);
				if (rule != null && kind != null) {
					for (name => field in rule.fields) {
						if (!frame.fields.contains(name)) {
							offer(name, Field, cursor.assigned ? name : name + " = ", fieldDetail(field),
								ruleText(schema, kind, name, schemaDoc));
						}
					}
					if (!frame.defaults) {
						for (child in rule.children) offer(child, Block, child);
					}
				}
			case Defaults:
				if (schema != null) {
					for (kind in schema.kinds()) offer(kind, Block, kind);
				}
			case Value(kind, name):
				final rule = schema == null || kind == null || name == null ? null : schema.fieldRule(kind, name);
				final target = rule == null ? null : Schema.referenceKind(rule.type);
				final values = rule?.values;
				final quoted = token != null && token.type == Text;
				if (values != null) {
					for (value in values) offer(value, Value, Json.print(Text(value)));
				} else if (rule != null && Schema.elementType(rule.type) == "Bool" && !quoted) {
					offer("true", Value, "true");
					offer("false", Value, "false");
				}
				if (!quoted && (target != null || (token != null && token.type == Identity))) {
					for (member in allParts) {
						final fileLabel = baseName(member.path);
						final doc:Null<String> = fileLabel == "" ? null : fileLabel;
						for (block in member.scan.headers) {
							final id = block.id;
							if (id != null && (target == null || target == "" || block.kind == target)) {
								offer("#" + id, Reference, "#" + id,
									block.label == null ? block.kind : block.kind + " " + block.label, doc);
							}
						}
					}
				}
			case ReferenceField(id):
				var kind:Null<String> = null;
				for (member in allParts) {
					for (block in member.scan.headers) {
						if (block.id == id) {
							kind = block.kind;
							break;
						}
					}
					if (kind != null) break;
				}
				if (kind != null && schema != null) {
					final rule = schema.rule(kind);
					if (rule != null) {
						for (name => field in rule.fields)
							offer(name, Field, name, fieldDetail(field), ruleText(schema, kind, name, schemaDoc));
					}
				}
				final target = document?.byId(id);
				if (target != null) {
					for (field in target.fields) {
						offer(field.name, Field, field.name, null,
							ruleText(schema, target.kind, field.name, schemaDoc));
					}
				} else {
					for (member in allParts) {
						final authored = member.scan.blockFields.get(id);
						if (authored == null) continue;
						for (name in authored) {
							offer(name, Field, name, null,
								kind == null ? null : ruleText(schema, kind, name, schemaDoc));
						}
					}
				}
			case Nowhere:
		}
		return items;
	}

	/** Diagnose a parsed `Document` against an optional `Schema` (or as a schema document itself). */
	public static function diagnoseDocument(document:Document, ?schema:Schema, ?context:Context,
			isSchemaDocument:Bool = false, mainPath:String = ""):Array<HxonDiagnostic> {
		final out:Array<HxonDiagnostic> = [];
		function pushProblem(problem:Problem, severity:HxonDiagnosticSeverity):Void {
			final diag = problemToDiagnostic(problem, document.source, severity, mainPath);
			if (!out.exists(other -> other.file == diag.file && other.start == diag.start
				&& other.message == diag.message)) {
				out.push(diag);
			}
		}
		if (isSchemaDocument) {
			for (problem in Schema.diagnoseSchema(document)) pushProblem(problem, Error);
		} else if (schema != null) {
			for (problem in schema.diagnose(document, context ?? new Context(), HxonPath.blockPath))
				pushProblem(problem, Error);
		} else {
			for (reference in document.references) {
				if (document.byId(reference.id) == null) {
					pushProblem(new Problem(reference.start, 'No block has the ID #${reference.id}',
						length: reference.end - reference.start, file: reference.file), Warning);
				}
			}
		}
		out.sort((left, right) -> left.file != right.file ? (left.file < right.file ? -1 : 1)
			: left.start - right.start);
		return out;
	}

	/** Convert a `std.document.Problem` into a typed `HxonDiagnostic`. */
	public static function problemToDiagnostic(problem:Problem, fallbackSource:String,
			severity:HxonDiagnosticSeverity, mainPath:String = ""):HxonDiagnostic {
		final file = problem.file;
		final path = file == null || file.path == "" ? mainPath : file.path;
		final start = problem.offset;
		final end = problem.offset + problem.length;
		final span = file != null ? spanOfRange(new SourceRange(file, start, end))
			: spanAt(fallbackSource, start, end);
		return new HxonDiagnostic(path, problem.message, span.line, span.column, span.endLine, span.endColumn, start,
			end, severity);
	}

	/** Inspect a parsed `Document` for a renameable `#id` under `offset`. */
	public static function prepareRenameInDocument(document:Document, sourceFile:SourceFile,
			offset:Int):Null<HxonRenameTarget> {
		final identity = identityAt(document, sourceFile, offset);
		if (identity == null || document.byId(identity.id) == null) return null;
		final innerRange = new SourceRange(sourceFile, identity.range.start + 1, identity.range.end);
		return new HxonRenameTarget(identity.id, spanOfRange(innerRange), spanOfRange(identity.range));
	}

	/** Rename block `#id` to `newName` inside a parsed `Document`, returning per-file edits. */
	public static function renameInDocument(document:Document, id:String, newName:String,
			mainPath:String = ""):Result<Array<HxonRenameEdit>, String> {
		final name = newName.removePrefix("#");
		if (name == id) return Ok([]);
		final target = document.byId(id);
		if (target == null) return Ok([]);
		final renamed = switch document.restructure([StructureEdit.Identify(target, name)], HxonPath.blockPath) {
			case Ok(next): next;
			case Err(problem): return Err('Cannot rename #$id to #$name: ${problem.message}');
		}
		final edits:Array<HxonRenameEdit> = [];
		for (index in 0...document.files.length) {
			final before = document.files[index];
			final filePath = before.path == "" ? mainPath : before.path;
			for (edit in wordEdits(before.text, renamed.files[index].text)) {
				final span = spanOfRange(new SourceRange(before, edit.start, edit.end));
				edits.push(new HxonRenameEdit(filePath, edit.start, edit.end, span.line, span.column, span.endLine,
					span.endColumn, edit.text));
			}
		}
		return Ok(edits);
	}

	/** Diff identifier/ID word replacements between two texts that differ only in replaced words. */
	public static function wordEdits(before:String, after:String):Array<{start:Int, end:Int, text:String}> {
		final old = Bytes.ofString(before);
		final next = Bytes.ofString(after);
		final result:Array<{start:Int, end:Int, text:String}> = [];
		var left = 0;
		var right = 0;
		while (left < old.length || right < next.length) {
			if (left < old.length && right < next.length && old.get(left) == next.get(right)) {
				left++;
				right++;
				continue;
			}
			var shared = 0;
			while (shared < left && HxonScan.idCharacter(old.get(left - shared - 1))) shared++;
			final start = left - shared;
			final from = right - shared;
			while (left < old.length && HxonScan.idCharacter(old.get(left))) left++;
			while (right < next.length && HxonScan.idCharacter(next.get(right))) right++;
			result.push({start: start, end: left, text: next.getString(from, right - from)});
		}
		return result;
	}

	// ---- Schema Formatting Helpers ----

	/** Compact single-line field detail (type, optional `[min..max]` bounds with units, and `required`). */
	public static function fieldDetail(field:FieldRule):String {
		var detail = field.type;
		final bounds = fieldBounds(field);
		final min = bounds.min;
		final max = bounds.max;
		if (min != null && max != null)
			detail += ' [${formatBound(min, bounds.minUnit)}..${formatBound(max, bounds.maxUnit)}]';
		else if (min != null) detail += ' [>= ${formatBound(min, bounds.minUnit)}]';
		else if (max != null) detail += ' [<= ${formatBound(max, bounds.maxUnit)}]';
		if (field.required) detail += ", required";
		return detail;
	}

	/** Markdown documentation summary of a schema field rule (type, values, bounds, default, description). */
	public static function ruleText(schema:Null<Schema>, kind:String, name:String,
			?schemaDoc:Document):Null<String> {
		final rule = schema?.fieldRule(kind, name);
		if (schema == null || rule == null) return null;
		var line = '`${rule.type}`';
		final values = rule.values;
		final bounds = fieldBounds(rule);
		final min = bounds.min;
		final max = bounds.max;
		final value = defaultText(schema, kind, name, schemaDoc);
		if (rule.required) line += ", required";
		if (values != null) line += ", one of " + [for (v in values) '`${Json.print(Text(v))}`'].join(", ");
		if (min != null) line += ', min `${formatBound(min, bounds.minUnit)}`';
		if (max != null) line += ', max `${formatBound(max, bounds.maxUnit)}`';
		if (value != null) line += ', default `${oneLine(value)}`';
		return rule.description == null ? line : line + "\n\n" + rule.description;
	}

	/** The default expression of `kind.name` formatted as HXON source text. */
	public static function defaultText(schema:Schema, kind:String, name:String,
			?schemaDoc:Document):Null<String> {
		if (schemaDoc != null && schemaDoc.roots.length > 0) {
			for (rule in schemaDoc.roots[0].children) {
				if (rule.labels.contains(kind)) {
					for (field in rule.children) {
						if (field.labels.contains(name)) {
							final value = field.field("default");
							if (value != null) return value.text();
						}
					}
				}
			}
		}
		final fallback = schema.fieldRule(kind, name)?.fallback;
		return fallback == null ? null : StructSchema.formatExpression(fallback);
	}

	/** Normalize an import path relative to the directory of `importerPath`. */
	public static function resolveImportPath(importerPath:String, target:String):String {
		final directory = importerPath.splitOnceLast("/")?.before;
		final full = directory == null ? target : directory + "/" + target;
		final parts:Array<String> = [];
		for (part in full.split("/")) {
			if (part == "" || part == ".") continue;
			if (part == ".." && parts.length > 0 && parts[parts.length - 1] != "..") parts.pop();
			else parts.push(part);
		}
		return (full.startsWith("/") ? "/" : "") + parts.join("/");
	}

	// ---- Internals ----

	static function parseBestEffort(source:String, resolveImport:Null<ImportResolver>, mainPath:String):{
		document:Null<Document>,
		problem:Null<Problem>
	} {
		final first = resolveImport != null ? Document.parseWithImports(source, resolveImport, mainPath)
			: Document.parse(source);
		return switch first {
			case Ok(doc): {document: doc, problem: null};
			case Err(problem):
				if (resolveImport != null) {
					switch Document.parse(source) {
						case Ok(own): {document: own, problem: problem};
						case Err(_): {document: null, problem: problem};
					}
				} else {document: null, problem: problem};
		}
	}

	static function collectParts(mainPath:String, mainScan:HxonScan,
			resolveImport:Null<ImportResolver>):Array<HxonScanPart> {
		final result:Array<HxonScanPart> = [{path: mainPath, scan: mainScan}];
		if (resolveImport == null) return result;
		final seen:Map<String, Bool> = [mainPath => true];
		final queue:Array<{path:String, scan:HxonScan, depth:Int}> = [{path: mainPath, scan: mainScan, depth: 0}];
		var cursor = 0;
		while (cursor < queue.length) {
			final current = queue[cursor++];
			if (current.depth >= MAX_IMPORT_DEPTH) continue;
			for (directive in current.scan.imports) {
				final target = directive.target;
				if (target == "" || target.startsWith("/") || target.contains("\\") || target.contains(":")) continue;
				final path = resolveImportPath(current.path, target);
				if (seen.exists(path)) continue;
				seen.set(path, true);
				switch resolveImport(path) {
					case Ok(text):
						final nextScan = new HxonScan(text);
						result.push({path: path, scan: nextScan});
						queue.push({path: path, scan: nextScan, depth: current.depth + 1});
					case Err(_):
				}
			}
		}
		return result;
	}

	static function definitionOfRange(range:SourceRange, originFile:SourceFile, mainPath:String,
			blockId:Null<String>):HxonDefinition {
		final from = range.from();
		final to = range.to();
		final filePath = range.file.path == "" ? mainPath : range.file.path;
		return new HxonDefinition(filePath, range.file != originFile, from.line, from.column, to.line, to.column,
			range.start, range.end, blockId);
	}

	static function fieldBounds(rule:FieldRule):{
		min:Null<Float>,
		max:Null<Float>,
		minUnit:Null<String>,
		maxUnit:Null<String>
	} {
		final range = rule.range;
		return {
			min: range != null ? range.min : rule.min,
			max: range != null ? range.max : rule.max,
			minUnit: range != null ? range.canonicalUnit : rule.minUnit,
			maxUnit: range != null ? range.canonicalUnit : rule.maxUnit
		};
	}

	static function formatBound(n:Float, unit:Null<String>):String {
		final text = StructSchema.formatNumber(n);
		return unit == null || unit == "" ? text : text + unit;
	}

	static function fieldAt(block:Block, offset:Int):Null<Field>
		return block.fields.find(field -> {
			final range = field.range();
			return touches(offset, range.start, range.end);
		});

	static function oneLine(text:String):String {
		final out = new StringBuilder();
		var space = false;
		for (cp in text.codePoints()) {
			if (cp == 32 || cp == 9 || cp == 10 || cp == 13 || cp == 11 || cp == 12) {
				space = true;
			} else {
				if (space) {
					out.appendChar(32);
					space = false;
				}
				out.appendChar(cp);
			}
		}
		if (space) out.appendChar(32);
		final flat = out.toString();
		if (flat.codePointCount() <= 80) return flat;
		final truncated = new StringBuilder();
		var count = 0;
		for (cp in flat.codePoints()) {
			if (count >= 79) break;
			truncated.appendChar(cp);
			count++;
		}
		truncated.append("…");
		return truncated.toString();
	}

	static function code(text:String):String return "```hxon\n" + text + "\n```";

	static function header(block:Block):String
		return block.kind + [for (label in block.labels) " " + Json.print(Text(label))].join("")
			+ (block.id == null ? "" : ' #${block.id}');

	static function summary(block:Block, loc:String):String {
		final lines = [
			for (field in block.fields.slice(0, SUMMARY_FIELDS)) '  ${field.name} = ${oneLine(field.text())}'
		];
		if (block.fields.length > SUMMARY_FIELDS) lines.push("  …");
		return code(lines.length == 0 ? header(block) + " { }" : header(block) + " {\n" + lines.join("\n") + "\n}")
			+ "\n\n" + loc;
	}

	static function fieldText(schema:Null<Schema>, schemaDoc:Null<Document>, kind:String, field:Field):String {
		final rule = ruleText(schema, kind, field.name, schemaDoc);
		return code('${field.name} = ${oneLine(field.text())}') + (rule == null ? "" : "\n\n" + rule);
	}

	static function origin(schema:Null<Schema>, schemaDoc:Null<Document>, block:Block, field:Field,
			placeOf:(SourceRange) -> String):String {
		var text = "Set at " + placeOf(field.range());
		final shared = block.inherited(field.name);
		final fallback = schema == null ? null : defaultText(schema, block.kind, field.name, schemaDoc);
		if (shared != null)
			text += ', over `${oneLine(shared.text())}` from `defaults ${block.kind}` at ' + placeOf(shared.range());
		else if (fallback != null) text += ', over the schema default `${oneLine(fallback)}`';
		return text + ".";
	}

	static function effective(schema:Null<Schema>, schemaDoc:Null<Document>, block:Block,
			placeOf:(SourceRange) -> String):String {
		final lines:Array<String> = [];
		final rule = schema?.rule(block.kind);
		final names = rule == null ? [for (field in block.fields) field.name] : [for (name in rule.fields.keys()) name];
		for (name in names) {
			final own = block.field(name);
			final found:Null<FieldProvenance> = schema == null ? (own == null ? null : Explicit(own))
				: schema.fieldProvenance(block, name);
			switch found {
				case Explicit(field):
					lines.push('- `$name = ${oneLine(field.text())}`, set at ${placeOf(field.range())}');
				case Inherited(field, scope):
					lines.push('- `$name = ${oneLine(field.text())}`, `defaults ${scope.kind}` at '
						+ placeOf(field.range()));
				case Contextual(_) | SchemaDefault(_):
					final value = schema == null ? null : defaultText(schema, block.kind, name, schemaDoc);
					lines.push(value == null ? '- `$name`, schema default'
						: '- `$name = ${oneLine(value)}`, schema default');
				case null:
					if (schema != null && schema.fieldRule(block.kind, name)?.required == true)
						lines.push('- `$name` is missing');
			}
		}
		return code(header(block)) + (lines.length == 0 ? "" : "\n\n" + lines.join("\n"));
	}

	static function baseName(path:String):String {
		final name = path.splitOnceLast("/")?.after ?? path;
		return name.splitOnceLast("\\")?.after ?? name;
	}

	static function positionAtBytes(bytes:Bytes, offset:Int):SourcePosition {
		var line = 1;
		var column = 1;
		final limit = offset < 0 ? 0 : (offset > bytes.length ? bytes.length : offset);
		for (i in 0...limit) {
			final c = bytes.get(i);
			if (c == 13 || c == 10) {
				if (c == 13 || i == 0 || bytes.get(i - 1) != 13) line++;
				column = 1;
			} else if ((c & 192) != 128) column++;
		}
		return new SourcePosition(line, column);
	}

	static function offsetAtBytes(bytes:Bytes, line:Int, column:Int):Int {
		final targetLine = line < 1 ? 1 : line;
		final targetCol = column < 1 ? 1 : column;
		var curLine = 1;
		var curCol = 1;
		var i = 0;
		while (i < bytes.length) {
			if (curLine > targetLine || (curLine == targetLine && curCol >= targetCol)) return i;
			final c = bytes.get(i);
			if (c == 13 || c == 10) {
				if (curLine == targetLine) return i;
				if (c == 13 && i + 1 < bytes.length && bytes.get(i + 1) == 10) i += 2;
				else i++;
				curLine++;
				curCol = 1;
			} else {
				i++;
				while (i < bytes.length && (bytes.get(i) & 192) == 128) i++;
				curCol++;
			}
		}
		return bytes.length;
	}

	static function spanAtBytes(bytes:Bytes, start:Int, end:Int):HxonSpan {
		final from = positionAtBytes(bytes, start);
		final to = positionAtBytes(bytes, end);
		return new HxonSpan(start, end, from.line, from.column, to.line, to.column);
	}
}
