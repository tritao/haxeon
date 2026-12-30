package editor.lsp;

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
 * LSP's wire shapes: what the handlers build of the compiler's and a check session's answers, and what they read of a request's
 * optional fields.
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

	/** The offsets of the LSP range `value` in `document`, clamped to its bounds. */
	public static function offsets(document:LspDocument, value:Dynamic):{start:ByteOffset, end:ByteOffset} return {
		start: LspProtocol.positionOffset(document, LspProtocol.required(value, "start")),
		end: LspProtocol.positionOffset(document, LspProtocol.required(value, "end"))
	};

	/** The offsets of the `range` parameter of `request` in `document`. */
	public static function rangeParameter(document:LspDocument, request:Dynamic):{start:ByteOffset,
		end:ByteOffset} return offsets(document,
		LspProtocol.required(LspProtocol.required(request, "params"), "range"));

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
