package std.schema;

import std.bytes.Bytes;
import std.collections.ReadonlyArray;
import std.document.Block;
import std.document.Document;
import std.document.DocumentVariant;
import std.document.Field;
import std.document.ImportResolver;
import std.document.SourceFile;
import std.expression.Context;
import std.expression.Units;
import std.expression.Value;
import std.json.Json;
import std.schema.HxonAssist.HxonCompletionItem;
import std.schema.HxonAssist.HxonHover;
import std.schema.HxonAssist.HxonScan;
import std.schema.HxonAssist.HxonToken;

/** What a hint reads of a `Binding<T>`, whatever `T` is: its document and the values it computed. */
interface HxonBoundDocument {
	/** The document bound. */
	public var document:Document {
		get;
	}

	/** The units and functions it was evaluated with. */
	public var context:Context {
		get;
	}

	/** Where the value of `block`'s field `name` comes from (`Binding.fieldProvenance`). */
	function fieldProvenance(block:Block, name:String):Null<FieldProvenance>;

	/** The prefix of `block`'s results (`Binding.key`). */
	function key(block:Block):Null<String>;

	/** The value computed for `path`, such as `room.id_a1.width`. */
	function resolveValue(path:String):Result<Value, String>;
}

private class BindingView<T> implements HxonBoundDocument {
	public var document:Document {
		get return binding.document;
	}

	public var context:Context {
		get return binding.context;
	}

	public function new(final binding:Binding<T>) {}

	public function fieldProvenance(block:Block, name:String):Null<FieldProvenance>
		return binding.fieldProvenance(block, name);

	public function key(block:Block):Null<String>
		return binding.key(block);

	public function resolveValue(path:String):Result<Value, String>
		return binding.model.resolve(path).mapErr(error -> '$error');
}

/** What to say about the text under the pointer: one line of title and one of detail, both plain text. */
struct HxonHint implements Equatable {
	public final title:String;
	public final detail:String = "";
}

/** One text that the schema allows at the caret. */
struct HxonSuggestion {
	/** What a list shows. */
	public final label:String;
	/** What goes into the source. */
	public final text:String;
	public final detail:Null<String> = null;
	public final doc:Null<String> = null;
}

/** What can be written at the caret. A suggestion replaces the codepoints from `start` to `end`. */
struct HxonCompletion {
	/** What is being completed, such as `wall.face`. */
	public final title:String;
	public final start:Int;
	public final end:Int;
	public final items:Array<HxonSuggestion>;
}

/**
 * `HxonAssist` for a source view: it takes the codepoint offsets a text field uses and answers in plain lines rather than
 * Markdown. Given the binding of the text it also shows what a formula evaluates to, and which values a block takes from its
 * `defaults` or its schema; given a variant, which file each value is written in.
 */
class HxonCodeHints {
	/** The most fields or values one hint lists. */
	static inline final MAX_VALUES = 6;

	static inline final JUMP = "  ·  Ctrl-click to jump";

	/** `binding`, for the hints of its text. */
	public static function bind<T>(binding:Binding<T>):HxonBoundDocument
		return new BindingView(binding);

	final index:HxonCodeIndex;
	final schema:Schema;
	final binding:Null<HxonBoundDocument>;
	final variant:Null<DocumentVariant>;
	final importResolver:Null<ImportResolver>;
	final sourcePath:Null<String>;
	var cachedScan:Null<HxonScan> = null;

	/**
	 * Hints for the text of `index`. `binding` and `variant` are used only while that text is the one they were made from.
	 * `importResolver` finds the files it imports, relative to `sourcePath`.
	 */
	public function new(index:HxonCodeIndex, schema:Schema, ?binding:HxonBoundDocument, ?variant:DocumentVariant,
			?importResolver:ImportResolver, ?sourcePath:String) {
		this.index = index;
		this.schema = schema;
		this.binding = binding;
		this.variant = variant;
		this.importResolver = importResolver;
		this.sourcePath = sourcePath;
	}

	function scanned():HxonScan {
		final current = cachedScan;
		if (current != null) return current;
		final next = HxonAssist.scan(index.source);
		cachedScan = next;
		return next;
	}

	// ---- Hover ----

	/** What to say about the codepoint `offset`, or null when there is nothing. */
	public function hover(offset:Int):Null<HxonHint> {
		final byteOffset = HxonCodeIndex.toByteOffset(index.source, offset);
		final bound = binding;
		if (bound != null && bound.document.files.length > 0 && bound.document.files[0].text == index.source)
			return hoverBound(bound, offset, byteOffset);
		return hoverText(offset, byteOffset);
	}

	/** A hint from the evaluated document. */
	function hoverBound(bound:HxonBoundDocument, offset:Int, byteOffset:Int):Null<HxonHint> {
		final document = bound.document;
		final mainFile = document.files[0];

		if (HxonAssist.referencePathAt(document, mainFile, byteOffset) != null) {
			final found = HxonAssist.hoverInDocument(document, mainFile, byteOffset, schema, null,
				HxonSourceLinks.fileName, sourcePath ?? "");
			if (found != null) return plainHint(found);
		}

		final identity = HxonAssist.identityAt(document, mainFile, byteOffset);
		if (identity != null) {
			final target = document.byId(identity.id);
			final used = document.references.exists(reference -> reference.file == mainFile
				&& HxonAssist.touches(byteOffset, reference.start, reference.end));
			return target == null || used ? referenceHint(document, identity.id) : blockHint(bound, target);
		}

		for (rule in HxonAssist.defaultBlocks(document)) {
			final field = rule.file == mainFile ? fieldAt(rule, byteOffset) : null;
			if (field != null) {
				final file = origin(blockPath(document, rule), field);
				return new HxonHint('${field.name} = ${oneLine(field.text())}', joined([
					"default for every " + rule.kind + (file == "" ? "" : " in " + file),
					ruleSummary(rule.kind, field.name)
				]));
			}
		}

		// A quoted ID in a reference field, such as `partition = "e0"`.
		final token = index.tokenAt(offset);
		final quotedTarget = token?.target;
		for (block in HxonAssist.documentBlocks(document)) {
			if (block.file != mainFile) continue;
			final field = fieldAt(block, byteOffset);
			if (field != null)
				return quotedTarget == null ? fieldHint(bound, block, field) : referenceHint(document, quotedTarget);
			if (HxonAssist.touches(byteOffset, block.start, headerEnd(block))) return blockHint(bound, block);
		}
		return quotedTarget == null ? null : referenceHint(document, quotedTarget);
	}

	/** A hint from the text alone, which need not be valid or even parse. */
	function hoverText(offset:Int, byteOffset:Int):Null<HxonHint> {
		final source = index.source;
		final token = index.tokenAt(offset);
		if (token?.kind == Comment) return null;
		final target = token?.target;
		final found = HxonAssist.hover(source, byteOffset, schema, importResolver, sourcePath);
		if (found != null) return target == null ? plainHint(found) : jumpHint(found);
		if (target != null) {
			final block = HxonAssist.blocks(source, importResolver, sourcePath, importResolver != null)
				.find(candidate -> candidate.id == target);
			if (block == null) return unresolved(target);
			final imported = block.file != "" && block.file != (sourcePath ?? "");
			return new HxonHint(header(block.kind, block.labels, block.id) + JUMP,
				imported ? '${HxonSourceLinks.fileName(block.file)}:${block.line}:${block.column}' : "");
		}

		var cursor = scanned().at(byteOffset);
		if (cursor.token == null) {
			// The pointer is on the first letter of a word, where a caret would be before it.
			final bytes = Bytes.ofString(source);
			if (byteOffset < bytes.length && HxonScan.wordCharacter(bytes.get(byteOffset)))
				cursor = scanned().at(byteOffset + 1);
		}
		final word = cursor.token;
		return switch cursor.place {
			case Value(kind, name) if (kind != null && name != null): ruleHint(kind, name);
			case Item(frame) if (word != null && word.type == Word):
				final kind = frame.kind;
				kind != null && schema.fieldRule(kind, word.text) != null ? ruleHint(kind, word.text) : null;
			default: null;
		};
	}

	function ruleHint(kind:String, name:String):Null<HxonHint> {
		final summary = ruleSummary(kind, name);
		return summary == "" ? null : new HxonHint('$kind.$name', summary);
	}

	static function unresolved(id:String):HxonHint
		return new HxonHint('Unresolved reference #$id');

	/** `found`, whose title is the header of a block, as a reference to that block. */
	static function jumpHint(found:HxonHover):HxonHint {
		final parts = codeFields(found.doc);
		final place = found.detail;
		if (place != null) parts.push(HxonSourceLinks.fileName(place));
		return new HxonHint(plainHeader(found.title) + JUMP, joined(parts));
	}

	static function plainHint(found:HxonHover):HxonHint {
		final title = found.title;
		return new HxonHint(title.contains(" = ") || title.startsWith("#") ? title : plainHeader(title),
			joined([found.detail ?? "", plainDoc(found.doc)]));
	}

	/** The block `id` as a reference to it shows it: its header, its first fields and the imported file it is in. */
	static function referenceHint(document:Document, id:String):HxonHint {
		final target = document.byId(id);
		if (target == null) return unresolved(id);
		final parts = [for (field in target.fields.slice(0, MAX_VALUES)) '${field.name} = ${oneLine(field.text())}'];
		if (target.file != document.files[0]) {
			final at = target.range().from();
			parts.push('${HxonSourceLinks.fileName(target.file.path)}:${at.line}:${at.column}');
		}
		return new HxonHint(header(target.kind, target.labels, target.id) + JUMP, joined(parts));
	}

	function fieldHint(bound:HxonBoundDocument, block:Block, field:Field):HxonHint {
		final file = origin(blockPath(bound.document, block), field);
		final hidden = block.inherited(field.name);
		return new HxonHint('${field.name} = ${oneLine(field.text())}${evaluated(bound, block, field)}', joined([
			file == "" ? "set here" : "set in " + file,
			hidden == null ? "" : 'instead of ${oneLine(hidden.text())} from defaults ${block.kind}',
			ruleSummary(block.kind, field.name)
		]));
	}

	/** The block's header, with the values it does not set itself and where each comes from: those of the schema last. */
	function blockHint(bound:HxonBoundDocument, block:Block):HxonHint {
		final title = header(block.kind, block.labels, block.id);
		final rule = schema.rule(block.kind);
		if (rule == null) return new HxonHint(title);
		final path = blockPath(bound.document, block);
		final given:Array<String> = [];
		final plain:Array<String> = [];
		function add(to:Array<String>, name:String, source:String):Void {
			final value = effective(bound, block, name);
			if (value != '""') to.push('$name = $value ($source)');
		}
		// A field the host fills in from the block that `type` names, as a door takes its size from its door type.
		final type = switch block.field("type")?.expression {
			case Text(id), Reference(id): bound.document.byId(id);
			default: null;
		};
		for (name in rule.fields.keys()) {
			switch bound.fieldProvenance(block, name) {
				case Inherited(field, scope):
					final holder = path.findIndex(outer -> outer.defaults.contains(scope));
					final file = origin(path.slice(0, holder + 1).concat([scope]), field);
					given.push('$name = ${oneLine(field.text())} (defaults ${scope.kind}, line ${field.range().from().line}'
						+ (file == "" ? ")" : ' of $file)'));
				case Contextual(_) if (type != null && type.field(name) != null):
					add(given, name, 'from ${type.kind} #${type.id}');
				case Contextual(_), SchemaDefault(_):
					add(plain, name, "schema default");
				case Explicit(_), null:
			}
		}
		final all = given.concat(plain);
		final rest = all.length - MAX_VALUES;
		return new HxonHint(title, joined(all.slice(0, MAX_VALUES)) + (rest > 0 ? '  ·  $rest more' : ""));
	}

	/** What a formula comes to. A literal says it already. */
	function evaluated(bound:HxonBoundDocument, block:Block, field:Field):String
		return switch field.expression {
			case Text(_), Boolean(_), Decimal(_, _), Negative(Decimal(_, _)), Nil, Reference(_), Items(_): "";
			default: " → " + effective(bound, block, field.name);
		};

	/** The value the document works with, wherever it comes from. */
	static function effective(bound:HxonBoundDocument, block:Block, name:String):String {
		final key = bound.key(block);
		return key == null ? "?" : switch bound.resolveValue(key + "." + name) {
			case Ok(value): valueText(bound, value);
			case Err(_): "?";
		};
	}

	static function valueText(bound:HxonBoundDocument, value:Value):String
		return switch value {
			case Number(amount, dimension):
				final unit = dimension == "" ? "" : Units.canonicalSuffix(bound.context, dimension) ?? " " + dimension;
				'${amount.roundTo(3)}$unit';
			case Text(text): oneLine(Json.print(Text(text)));
			case Boolean(on): on ? "true" : "false";
			case Nil: "null";
			case List(items): oneLine("[" + [for (item in items) valueText(bound, item)].join(", ") + "]");
			case Record(_): "{…}";
		};

	function origin(path:Array<Block>, field:Field):String
		return variant?.fieldSource(path, field)?.fileName() ?? "";

	/** What the schema says of a field, in one line. */
	function ruleSummary(kind:String, name:String):String {
		final rule = schema.fieldRule(kind, name);
		if (rule == null) return schema.rule(kind) == null ? "" : '$kind has no field $name';
		final target = Schema.referenceKind(rule.type);
		final values = rule.values;
		final type = if (values != null) "one of " + [for (value in values) value == "" ? '""' : value].join(", ");
		else if (target == null) HxonAssist.fieldDetail(rule).replace("quantity:", "");
		else (rule.type.contains("List<") ? "references to " : "reference to ") + (target == "" ? "any block" : target);
		final fallback = HxonAssist.defaultText(schema, kind, name);
		return joined([type, fallback == null ? "" : 'default ${oneLine(fallback)}', rule.description ?? ""]);
	}

	// ---- Completion ----

	/** The fields, blocks, values or references that the schema allows at the caret, a codepoint offset; null for none. */
	public function complete(offset:Int):Null<HxonCompletion> {
		final source = index.source;
		final byteOffset = HxonCodeIndex.toByteOffset(source, offset);
		var queryOffset = byteOffset;
		var cursor = scanned().at(byteOffset);
		// Right after a closed text the caret is in no place; offer the other values, so that it can be changed.
		if (cursor.place == Nowhere && byteOffset > 0) {
			final inside = scanned().at(byteOffset - 1);
			final text = inside.token;
			if (text != null && text.type == Text && text.end == byteOffset && inside.place.match(Value(_, _))) {
				queryOffset = byteOffset - 1;
				cursor = inside;
			}
		}

		final found = HxonAssist.complete(source, queryOffset, schema, importResolver, sourcePath);
		if (found.length == 0) return null;
		final token = cursor.token;
		final openText = token != null && token.type == Text && (token.text == "\"" || !token.text.endsWith("\""));

		var inBody = false;
		final title = switch cursor.place {
			case Value(kind, name): kind == null || name == null ? "Value" : '$kind.$name';
			case ReferenceField(id): '#$id.';
			case Defaults: "defaults";
			case Item(frame):
				inBody = frame.kind != null;
				frame.kind == null ? schema.root : "Add to " + frame.kind;
			case Nowhere: "";
		};
		final required:Array<HxonSuggestion> = [];
		final optional:Array<HxonSuggestion> = [];
		for (item in found) {
			final needed = item.kind == Field && item.detail != null && item.detail.contains("required");
			(needed ? required : optional).push(suggestion(item, inBody));
		}
		final items = matching(required.concat(optional), token, byteOffset);
		return items.length == 0 ? null : new HxonCompletion(title,
			HxonCodeIndex.toCodepointOffset(source, found[0].replaceStart),
			openText ? offset : HxonCodeIndex.toCodepointOffset(source, found[0].replaceEnd), items);
	}

	static function suggestion(item:HxonCompletionItem, inBody:Bool):HxonSuggestion
		return switch item.kind {
			case Block if (inBody):
				new HxonSuggestion('${item.label} { }', '${item.insertText} ', item.detail, item.doc);
			case Field, Block:
				new HxonSuggestion(item.label, item.insertText, item.detail, item.doc);
			case Value:
				new HxonSuggestion(item.label == "" ? '""' : item.label, item.insertText, item.detail, item.doc);
			case Reference:
				final name = referenceLabel(item.detail);
				final detail = item.detail == null ? item.doc : item.doc == null ? item.detail
					: '${item.detail} (${item.doc})';
				new HxonSuggestion(name == "" ? item.label : '${item.label} $name', item.insertText, detail, item.doc);
		};

	/** What is typed narrows the list. A complete choice shows the others instead, so that it can be changed. */
	static function matching(items:Array<HxonSuggestion>, token:Null<HxonToken>,
			byteOffset:Int):Array<HxonSuggestion> {
		if (token == null) return items;
		if (items.exists(item -> item.text.trim() == token.text))
			return items.filter(item -> item.text.trim() != token.text);
		final typed = Bytes.ofString(token.text);
		final prefix = typed.getString(0, (byteOffset - token.start).clamp(0, typed.length)).toLowerCase();
		return items.filter(item -> item.text.toLowerCase().startsWith(prefix));
	}

	// ---- Text ----

	static function fieldAt(block:Block, byteOffset:Int):Null<Field>
		return block.fields.find(field -> {
			final range = field.range();
			return HxonAssist.touches(byteOffset, range.start, range.end);
		});

	/** The byte past a block's kind and ID, which end before its first field or child. */
	static function headerEnd(block:Block):Int {
		final named = block.start + block.kind.byteLength();
		final body = if (block.fields.length > 0) block.fields[0].start
			else if (block.children.length > 0) block.children[0].start else block.range().end;
		return named.max(block.idRange()?.end ?? named).min(body);
	}

	/** The blocks of the main file from the root down to `target`, or to the `defaults` block it is. */
	static function blockPath(document:Document, target:Block):Array<Block> {
		final mainFile:SourceFile = document.files[0];
		final path:Array<Block> = [];
		function enter(blocks:Array<Block>):Bool {
			for (block in blocks) {
				if (block != target && block.file != mainFile) continue;
				path.push(block);
				if (block == target || enter(block.children) || enter(block.defaults)) return true;
				path.pop();
			}
			return false;
		}
		if (!enter(document.roots)) _ = enter(mainFile.defaultBlocks());
		return path;
	}

	static function header(kind:String, labels:ReadonlyArray<String>, id:Null<String>):String {
		final label = labels.length > 0 ? labels[0] : "";
		return kind + (label == "" ? "" : " " + label) + (id == null ? "" : "  #" + id);
	}

	/** A header as `HxonAssist` writes it, `kind "Label" #id`, as `header` does. */
	static function plainHeader(raw:String):String {
		final split = raw.splitOnce(" ");
		if (split == null) return raw;
		var label = split.after.trim();
		var id:Null<String> = null;
		if (label.startsWith("#")) {
			id = label.removePrefix("#");
			label = "";
		} else {
			final tail = label.splitOnceLast(" #");
			if (tail != null && !tail.after.contains("\"")) {
				id = tail.after;
				label = tail.before.trim();
			}
		}
		return header(split.before, [unquoted(label)], id);
	}

	/** The label in the detail of a reference, `kind "Label"`, or `""`. */
	static function referenceLabel(detail:Null<String>):String {
		final split = detail?.splitOnce(" ");
		return split == null ? "" : unquoted(split.after);
	}

	static function unquoted(text:String):String
		return switch Json.parse(text) {
			case Ok(Text(value)): value;
			default: text;
		};

	/** The first field assignments in the code blocks of a Markdown text. */
	static function codeFields(doc:String):Array<String>
		return markdownLines(doc, true).filter(line -> line.contains(" = ") && !line.endsWith("{")).slice(0,
			MAX_VALUES);

	/** The first lines of a Markdown text outside its code blocks, without their markup, as one line. */
	static function plainDoc(doc:String):String
		return joined([for (line in markdownLines(doc, false).slice(0, MAX_VALUES)) {
			final clean = line.removePrefix("- ").replace("`", "");
			clean.contains("one of \"") ? clean.replace("\"", "") : clean;
		}]);

	/** The lines of a Markdown text that are in its code blocks, or outside them, trimmed and not empty. */
	static function markdownLines(doc:String, code:Bool):Array<String> {
		final lines:Array<String> = [];
		var inCode = false;
		for (line in doc.split("\n")) {
			final trimmed = line.trim();
			if (trimmed.startsWith("```")) inCode = !inCode;
			else if (inCode == code && trimmed != "") lines.push(trimmed);
		}
		return lines;
	}

	static function joined(parts:Array<String>):String
		return parts.filter(part -> part != "").join("  ·  ");

	static function oneLine(text:String):String {
		final line = text.split("\n").map(part -> part.trim()).join(" ");
		return line.codePointCount() <= 60 ? line : HxonCodeIndex.slice(line, 0, 59) + "…";
	}
}
