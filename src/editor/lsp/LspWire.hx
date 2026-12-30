package editor.lsp;

import compiler.core.InternalError;
import compiler.driver.CompilerServerProtocol.ServedRange;
import editor.lsp.DocumentStore.LspDocument;
import runtime.DynamicAccess;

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
	/** Field `name` of `value`, null when there is no value. */
	public static function field(value:Dynamic, name:String):Dynamic
		return value == null ? null : DynamicAccess.field(value, name);

	/** The field at `path` below `value`, null when any step of it is missing. */
	public static function dig(value:Dynamic, path:Array<String>):Dynamic {
		for (name in path)
			value = field(value, name);
		return value;
	}

	/** Field `name` of `value`, which a request must have. */
	public static function required(value:Dynamic, name:String):Dynamic {
		var found = DynamicAccess.field(value, name);
		if (found == null)
			throw new InternalError('Missing field "$name"');
		return found;
	}

	public static function requiredString(value:Dynamic, name:String):String {
		var found = required(value, name);
		if (!(found is String))
			throw new InternalError('Field "$name" must be a string');
		return cast found;
	}

	public static function requiredInt(value:Dynamic, name:String):Int {
		var found = required(value, name);
		if (!(found is Int))
			throw new InternalError('Field "$name" must be an integer');
		return cast found;
	}

	/** The `position` parameter of `request`. */
	public static function position(request:Dynamic):Dynamic
		return required(required(request, "params"), "position");

	/** The offset of the LSP position `value` in `document`, clamped to its bounds. */
	public static function positionOffset(document:LspDocument, value:Dynamic):ByteOffset
		return document.clampedOffset(requiredInt(value, "line"), requiredInt(value, "character"));

	/** The offsets of the LSP range `value` in `document`, clamped to its bounds. */
	public static function offsets(document:LspDocument, value:Dynamic):{start:ByteOffset, end:ByteOffset} return {
		start: positionOffset(document, required(value, "start")),
		end: positionOffset(document, required(value, "end"))
	};

	/** The offsets of the `range` parameter of `request` in `document`. */
	public static function rangeParameter(document:LspDocument, request:Dynamic):{start:ByteOffset,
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

	/** The workspace edit of `edits`, by file, versioned for those of `documents` (null for a file not open). */
	public static function workspaceEdit(documents:DocumentStore, edits:Array<FileEdit>):Dynamic {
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
		return {documentChanges: [for (uri in order)
			{
				textDocument: {
					uri: uri,
					version: versions.get(uri)
				},
				edits: changes.get(uri)
			}]};
	}

	/** A diagnostic; `unnecessary` has editors fade its range instead of underlining it. */
	public static function diagnostic(range:LspRange, severity:Int, source:String, message:String, ?code:String,
			unnecessary = false):Dynamic {
		var json:Dynamic = {
			range: range,
			severity: severity,
			source: source,
			message: message
		};
		optional(json, "code", code);
		if (unnecessary)
			DynamicAccess.setField(json, "tags", [1]);
		return json;
	}

	/** The parameters of `textDocument/publishDiagnostics`; `version` is the one of an open document. */
	public static function publishDiagnostics(uri:String, diagnostics:Array<Dynamic>, ?version:Int):Dynamic {
		var json:Dynamic = {uri: uri, diagnostics: diagnostics};
		optional(json, "version", version);
		return json;
	}

	public static function codeAction(title:String, kind:String, edit:Dynamic, ?diagnostics:Array<Dynamic>,
			?preferred:Bool):Dynamic {
		var json:Dynamic = {title: title, kind: kind, edit: edit};
		optional(json, "diagnostics", diagnostics);
		optional(json, "isPreferred", preferred);
		return json;
	}

	/** A completion item of the CompletionItemKind `kind`; `insertTextFormat` is 2 for a snippet, else 1. */
	public static function completionItem(label:String, kind:Int, edit:LspTextEdit, insertTextFormat:Int,
			?detail:String, ?sortText:String, ?filterText:String, ?documentation:String):Dynamic {
		var json:Dynamic = {
			label: label,
			kind: kind,
			insertTextFormat: insertTextFormat,
			textEdit: edit
		};
		optional(json, "detail", detail);
		optional(json, "sortText", sortText);
		optional(json, "filterText", filterText);
		if (documentation != null)
			DynamicAccess.setField(json, "documentation", markdown(documentation));
		return json;
	}

	static function optional(json:Dynamic, name:String, value:Dynamic):Void {
		if (value != null)
			DynamicAccess.setField(json, name, value);
	}

	public static function markdown(value:String):Dynamic
		return {kind: "markdown", value: value};

	public static function documentSymbol(name:String, kind:String, detail:String, range:LspRange):Dynamic
		return {
			name: name,
			kind: symbolKind(kind),
			detail: detail,
			range: range,
			selectionRange: range
		};

	public static function workspaceSymbol(name:String, kind:String, container:Null<String>, deprecated:Bool,
			location:Dynamic):Dynamic
		return {
			name: name,
			kind: symbolKind(kind),
			containerName: container,
			tags: deprecated ? [1] : null,
			location: location
		};

	/** An item of a call or type hierarchy, whose `data` its follow-up requests send back. */
	public static function hierarchyItem(name:String, kind:String, detail:String, uri:String, range:LspRange,
			data:Dynamic):Dynamic
		return {
			name: name,
			kind: symbolKind(kind),
			detail: detail,
			uri: uri,
			range: range,
			selectionRange: range,
			data: data
		};

	public static function documentHighlight(range:LspRange, write:Bool):Dynamic
		return {range: range, kind: write ? 3 : 2};

	public static function inlayHint(document:LspDocument, position:Int, label:String, kind:String, paddingLeft:Bool,
			paddingRight:Bool):Dynamic
		return {
			position: document.position(ByteOffset.of(position)),
			label: label,
			kind: kind == "type" ? 1 : 2,
			paddingLeft: paddingLeft,
			paddingRight: paddingRight
		};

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
