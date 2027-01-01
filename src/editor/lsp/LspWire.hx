package editor.lsp;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.service.EditorMessages.ServedRange;
import editor.lsp.DocumentStore.LspDocument;
import std.json.JsonField;
import std.json.JsonValue;
import std.json.JsonWriter;

/** A value of the wire that writes itself: what a response's result and a notification's params are. */
interface LspJson {
	function write(out:JsonWriter):Void;
}

/** A `LspJson` that `body` writes, as one value. */
private class LspBody implements LspJson {
	final body:(JsonWriter) -> Void;

	public function new(@:escaping body:(JsonWriter) -> Void)
		this.body = body;

	public function write(out:JsonWriter):Void
		body(out);
}

/** A diagnostic; `unnecessary` has editors fade its range instead of underlining it. */
class LspDiagnostic implements LspJson {
	public final range:LspRange;
	public final severity:Int;
	public final source:String;
	public final message:String;
	public final code:Null<String>;
	public final unnecessary:Bool;

	public function new(range:LspRange, severity:Int, source:String, message:String, ?code:String,
			unnecessary = false) {
		this.range = range;
		this.severity = severity;
		this.source = source;
		this.message = message;
		this.code = code;
		this.unnecessary = unnecessary;
	}

	public function write(out:JsonWriter):Void {
		out.beginObject();
		LspWire.writeRange(out.name("range"), range);
		out.name("severity").int(severity).name("source").string(source).name("message").string(message);
		if (code != null)
			out.name("code").string(code);
		if (unnecessary)
			out.name("tags").beginArray().int(1).endArray();
		out.endObject();
	}
}

/** A completion item of the CompletionItemKind `kind`; `insertTextFormat` is 2 for a snippet, else 1. */
class LspCompletionItem implements LspJson {
	final label:String;
	final kind:Int;
	final edit:LspTextEdit;
	final insertTextFormat:Int;
	final detail:Null<String>;
	final sortText:Null<String>;
	final filterText:Null<String>;
	final documentation:Null<String>;

	/** The edits beside the item's own, such as the import it needs. */
	public var additionalTextEdits:Null<Array<LspTextEdit>> = null;

	/** What `completionItem/resolve` is sent back. */
	public var data:Null<LspJson> = null;

	public function new(label:String, kind:Int, edit:LspTextEdit, insertTextFormat:Int, ?detail:String,
			?sortText:String, ?filterText:String, ?documentation:String) {
		this.label = label;
		this.kind = kind;
		this.edit = edit;
		this.insertTextFormat = insertTextFormat;
		this.detail = detail;
		this.sortText = sortText;
		this.filterText = filterText;
		this.documentation = documentation;
	}

	public function write(out:JsonWriter):Void {
		out.beginObject().name("label").string(label).name("kind").int(kind).name("insertTextFormat")
			.int(insertTextFormat);
		LspWire.writeTextEdit(out.name("textEdit"), edit);
		if (detail != null)
			out.name("detail").string(detail);
		if (sortText != null)
			out.name("sortText").string(sortText);
		if (filterText != null)
			out.name("filterText").string(filterText);
		if (documentation != null)
			LspWire.markdown(documentation).write(out.name("documentation"));
		var edits = additionalTextEdits;
		if (edits != null)
			LspWire.writeTextEdits(out.name("additionalTextEdits"), edits);
		var extra = data;
		if (extra != null)
			extra.write(out.name("data"));
		out.endObject();
	}
}

/** A field that replaces, or follows, those of an echoed object (`LspWire.echo`). */
typedef LspField = {
	var name:String;
	var value:LspJson;
}

/** A zero-based line and UTF-16 character. */
typedef LspPosition = {
	var line:Int;
	var character:Int;
}

typedef LspRange = {
	var start:LspPosition;
	var end:LspPosition;
}

typedef LspLocation = {
	var uri:String;
	var range:LspRange;
}

typedef LspTextEdit = {
	var range:LspRange;
	var newText:String;
}

/** An edit of a code action or a rename: its file on disk, its range, and its text. */
typedef FileEdit = {
	var path:String;
	var range:LspRange;
	var newText:String;
}

/**
 * LSP's wire shapes: what the handlers build of the compiler's and a check session's answers, and what they read of a request.
 * A builder leaves an absent optional field out rather than writing it as null.
 */
class LspWire {
	/** Field `name` of `value`: null when there is no such value or field, or it is `null`. */
	public static function field(value:Null<JsonValue>, name:String):Null<JsonValue>
		return value == null ? null : JsonValues.present(value.field(name));

	/** The field at `path` below `value`, null when any step of it is missing. */
	public static function dig(value:Null<JsonValue>, path:Array<String>):Null<JsonValue> {
		for (name in path)
			value = field(value, name);
		return value;
	}

	/** The string `value` is, or null when it is none. */
	public static function text(value:Null<JsonValue>):Null<String>
		return JsonText.textOf(value);

	/** Field `name` of `value`, which a request must have. */
	public static function required(value:Null<JsonValue>, name:String):JsonValue {
		var found = field(value, name);
		if (found == null)
			throw new InternalError('Missing field "$name"');
		return found;
	}

	public static function requiredString(value:Null<JsonValue>, name:String):String {
		var found = text(required(value, name));
		if (found == null)
			throw new InternalError('Field "$name" must be a string');
		return found;
	}

	public static function requiredInt(value:Null<JsonValue>, name:String):Int {
		var found = JsonText.intOf(required(value, name));
		if (found == null)
			throw new InternalError('Field "$name" must be an integer');
		return found;
	}

	/** The `position` parameter of `request`. */
	public static function position(request:JsonValue):JsonValue
		return required(required(request, "params"), "position");

	/** The offset of the LSP position `value` in `document`, clamped to its bounds. */
	public static function positionOffset(document:LspDocument, value:JsonValue):ByteOffset
		return document.clampedOffset(requiredInt(value, "line"), requiredInt(value, "character"));

	/** The offsets of the LSP range `value` in `document`, clamped to its bounds. */
	public static function offsets(document:LspDocument, value:JsonValue):{start:ByteOffset, end:ByteOffset} return {
		start: positionOffset(document, required(value, "start")),
		end: positionOffset(document, required(value, "end"))
	};

	/** The offsets of the `range` parameter of `request` in `document`. */
	public static function rangeParameter(document:LspDocument, request:JsonValue):{start:ByteOffset,
		end:ByteOffset} return offsets(document,
		required(required(request, "params"), "range"));

	/** The range from `start` to `end` of `document`. */
	public static function range(document:LspDocument, start:Int, end:Int):LspRange
		return LspProtocol.sourceRange(document.snapshot, start, end);

	public static function servedRange(range:ServedRange):LspRange
		return {
			start: {line: range.startLine, character: range.startCharacter},
			end: {line: range.endLine, character: range.endCharacter}
		};

	public static function textEdit(range:LspRange, newText:String):LspTextEdit
		return {range: range, newText: newText};

	/** The value `body` writes. */
	public static function json(@:escaping body:(JsonWriter) -> Void):LspJson
		return new LspBody(body);

	/** `value`, JSON nothing here has a type for: a client's own. */
	public static function untyped(value:Null<JsonValue>):LspJson
		return json(out -> writeUntyped(out, value));

	/** `text`, already the JSON of one value. */
	public static function written(text:String):LspJson
		return json(out -> out.raw(text));

	/** `items` as an array. */
	public static function list<T:LspJson>(items:Array<T>):LspJson
		return json(out -> writeList(out, items));

	/** `value` as JSON text. */
	public static function encode(value:LspJson):String {
		var out = JsonText.writer();
		value.write(out);
		return out.toString();
	}

	/** Writes `value`, which a client sent, as it was read. */
	public static function writeUntyped(out:JsonWriter, value:Null<JsonValue>):Void
		JsonValues.write(out, value);

	public static function writeList<T:LspJson>(out:JsonWriter, items:Array<T>):Void {
		out.beginArray();
		for (item in items)
			item.write(out);
		out.endArray();
	}

	/** The object `value` a client sent, with `fields` in place of its fields of those names, or after them. */
	public static function echo(value:JsonValue, fields:Array<LspField>):LspJson
		return json(out -> {
			out.beginObject();
			var sent:Array<JsonField> = [];
			switch value {
				case Object(object):
					for (field in object)
						sent.push(field);
				case _:
			}
			for (entry in sent) {
				out.name(entry.name);
				var replaced = fields.find(field -> field.name == entry.name);
				if (replaced != null)
					replaced.value.write(out);
				else
					writeUntyped(out, entry.value);
			}
			for (field in fields)
				if (!sent.exists(entry -> entry.name == field.name))
					field.value.write(out.name(field.name));
			out.endObject();
		});

	public static function writePosition(out:JsonWriter, position:LspPosition):Void
		out.beginObject().name("character").int(position.character).name("line").int(position.line).endObject();

	/** A range, `end` before `start` unless `startFirst`: the order clients have had of each kind of answer. */
	public static function writeRange(out:JsonWriter, range:LspRange, startFirst = false):Void {
		out.beginObject();
		if (startFirst)
			writePosition(out.name("start"), range.start);
		writePosition(out.name("end"), range.end);
		if (!startFirst)
			writePosition(out.name("start"), range.start);
		out.endObject();
	}

	public static function writeRanges(out:JsonWriter, ranges:Array<LspRange>):Void {
		out.beginArray();
		for (range in ranges)
			writeRange(out, range);
		out.endArray();
	}

	public static function writeTextEdit(out:JsonWriter, edit:LspTextEdit):Void {
		out.beginObject().name("newText").string(edit.newText);
		writeRange(out.name("range"), edit.range);
		out.endObject();
	}

	public static function writeTextEdits(out:JsonWriter, edits:Array<LspTextEdit>):Void {
		out.beginArray();
		for (edit in edits)
			writeTextEdit(out, edit);
		out.endArray();
	}

	public static function location(location:LspLocation):LspJson
		return json(out -> writeLocation(out, location));

	public static function writeLocation(out:JsonWriter, location:LspLocation):Void {
		out.beginObject();
		writeRange(out.name("range"), location.range);
		out.name("uri").string(location.uri).endObject();
	}

	/** The workspace edit of `edits`, by file, versioned for those of `documents` (null for a file not open). */
	public static function workspaceEdit(documents:DocumentStore, edits:Array<FileEdit>):LspJson {
		var changes:Map<String, Array<LspTextEdit>> = [],
			versions:Map<String, Int> = [],
			order:Array<String> = [];
		for (edit in edits) {
			var uri = documents.uri(edit.path),
				open = documents.forPath(edit.path),
				existing = changes.get(uri);
			if (existing == null) {
				changes.set(uri, existing = []);
				order.push(uri);
			}
			if (open != null)
				versions.set(uri, open.version);
			existing.push(textEdit(edit.range, edit.newText));
		}
		return json(out -> {
			out.beginObject().name("documentChanges").beginArray();
			for (uri in order) {
				out.beginObject().name("edits");
				writeTextEdits(out, changes.get(uri) ?? []);
				out.name("textDocument").beginObject().name("uri").string(uri).name("version");
				var version = versions.get(uri);
				if (version == null)
					out.nil();
				else
					out.int(version);
				out.endObject().endObject();
			}
			out.endArray().endObject();
		});
	}

	/** The parameters of `textDocument/publishDiagnostics`; `version` is the one of an open document. */
	public static function publishDiagnostics(uri:String, diagnostics:Array<LspDiagnostic>, ?version:Int):LspJson
		return json(out -> {
			out.beginObject().name("uri").string(uri);
			writeList(out.name("diagnostics"), diagnostics);
			if (version != null)
				out.name("version").int(version);
			out.endObject();
		});

	public static function codeAction(title:String, kind:String, edit:LspJson, ?diagnostics:Array<LspDiagnostic>,
			?preferred:Bool):LspJson
		return json(out -> {
			out.beginObject().name("title").string(title).name("kind").string(kind);
			edit.write(out.name("edit"));
			if (diagnostics != null)
				writeList(out.name("diagnostics"), diagnostics);
			if (preferred != null)
				out.name("isPreferred").bool(preferred);
			out.endObject();
		});

	public static function markdown(value:String):LspJson
		return markup("markdown", value);

	public static function markup(kind:String, value:String):LspJson
		return json(out -> out.beginObject().name("kind").string(kind).name("value").string(value).endObject());

	/** A hover over `range`, or none, showing `contents`. */
	public static function hover(contents:LspJson, ?range:LspRange):LspJson
		return json(out -> {
			out.beginObject();
			contents.write(out.name("contents"));
			if (range != null)
				writeRange(out.name("range"), range);
			out.endObject();
		});

	/** The text `textDocument/prepareRename` would rename. */
	public static function renameTarget(range:LspRange, placeholder:String):LspJson
		return json(out -> {
			out.beginObject();
			writeRange(out.name("range"), range);
			out.name("placeholder").string(placeholder).endObject();
		});

	/** `values`, none of them negative, as a JSON array, built whole rather than a token each. */
	public static function writeIntegers(out:JsonWriter, values:Array<Int>):Void {
		var length = 2;
		for (value in values) {
			var rest = value;
			do {
				length++;
				rest = (rest / 10).toInt();
			} while (rest > 0);
			length++;
		}
		if (values.length > 0)
			length--;
		// Written from the end, where each number's last digit is.
		var text = std.bytes.Bytes.alloc(length), position = length - 1, index = values.length;
		text.set(position, "]".code);
		while (index-- > 0) {
			var rest = values[index];
			do {
				var tenth = (rest / 10).toInt();
				text.set(--position, "0".code + rest - tenth * 10);
				rest = tenth;
			} while (rest > 0);
			if (index > 0)
				text.set(--position, ",".code);
		}
		text.set(0, "[".code);
		out.raw(text.getString(0, length));
	}

	/** A `SemanticTokens` answer without a `resultId`: one of a range, or of text alone. */
	public static function semanticTokens(data:Array<Int>):LspJson
		return json(out -> {
			out.beginObject();
			writeIntegers(out.name("data"), data);
			out.endObject();
		});

	public static function completionList(incomplete:Bool, items:Array<LspCompletionItem>):LspJson
		return json(out -> {
			out.beginObject().name("isIncomplete").bool(incomplete);
			writeList(out.name("items"), items);
			out.endObject();
		});

	public static function documentSymbol(name:String, kind:String, detail:String, range:LspRange):LspJson
		return json(out -> {
			out.beginObject().name("name").string(name).name("kind").int(symbolKind(kind)).name("detail")
				.string(detail);
			writeRange(out.name("range"), range);
			writeRange(out.name("selectionRange"), range);
			out.endObject();
		});

	/** A symbol's location is whole (`range`), or only its file's until `workspaceSymbol/resolve` asks. */
	public static function workspaceSymbol(name:String, kind:String, container:Null<String>, deprecated:Bool,
			uri:String, range:Null<LspRange>, ?data:LspJson):LspJson
		return json(out -> {
			out.beginObject().name("name").string(name).name("kind").int(symbolKind(kind)).name("containerName")
				.string(container).name("tags");
			if (deprecated)
				out.beginArray().int(1).endArray();
			else
				out.nil();
			out.name("location");
			if (range == null)
				out.beginObject().name("uri").string(uri).endObject();
			else
				writeLocation(out, {uri: uri, range: range});
			if (data != null)
				data.write(out.name("data"));
			out.endObject();
		});

	/** An item of a call or type hierarchy, whose `data` its follow-up requests send back. */
	public static function hierarchyItem(name:String, kind:String, detail:String, uri:String, range:LspRange,
			data:LspJson):LspJson
		return json(out -> {
			out.beginObject().name("name").string(name).name("kind").int(symbolKind(kind)).name("detail").string(detail)
				.name("uri").string(uri);
			writeRange(out.name("range"), range);
			writeRange(out.name("selectionRange"), range);
			data.write(out.name("data"));
			out.endObject();
		});

	/** A caller (`direction` "from") or a callee ("to") of a call hierarchy item, and where it calls. */
	public static function hierarchyCall(direction:String, item:LspJson, ranges:Array<LspRange>):LspJson
		return json(out -> {
			out.beginObject();
			item.write(out.name(direction));
			writeRanges(out.name("fromRanges"), ranges);
			out.endObject();
		});

	public static function documentHighlight(range:LspRange, write:Bool):LspJson
		return json(out -> {
			out.beginObject();
			writeRange(out.name("range"), range);
			out.name("kind").int(write ? 3 : 2).endObject();
		});

	public static function inlayHint(document:LspDocument, position:Int, label:String, kind:String, paddingLeft:Bool,
			paddingRight:Bool):LspJson {
		var at = document.position(ByteOffset.of(position));
		return json(out -> {
			out.beginObject();
			writePosition(out.name("position"), at);
			out.name("label").string(label).name("kind").int(kind == "type" ? 1 : 2).name("paddingLeft")
				.bool(paddingLeft).name("paddingRight").bool(paddingRight).endObject();
		});
	}

	public static function symbolKind(kind:String):Int
		return switch kind {
			case "class": 5;
			case "struct": 23;
			case "method": 6;
			case "field": 8;
			case "function": 12;
			case "enum": 10;
			case "interface": 11;
			case "type": 26;
			default: 13;
		};

	public static function completionKind(kind:String):Int
		return switch kind {
			case "method": 2;
			case "function": 3;
			case "field": 5;
			case "class": 7;
			case "struct": 22;
			case "interface": 8;
			case "enum": 13;
			case "enumCase": 20;
			default: 6;
		};
}
