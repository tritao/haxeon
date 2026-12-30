import compiler.core.CancellationToken;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import runtime.DynamicAccess;
import workspace.FileUri;

/** Shared helpers for the LSP tooling suites. The focused ones call the server through `LspTestClient`, which limits each call. */
class LspTestSupport {
	/**
		The UTF-8 byte offset of the first `needle` in `text` that starts at byte `from` or later, as compiler spans and
		`LanguageService` count, or -1 when there is none.
	 **/
	public static function byteOf(text:String, needle:String, from = 0):Int {
		var at = text.find(needle, text.utf8Bytes().textIndex(from));
		return at == null ? -1 : text.slice(text.startIndex(), at).byteLength();
	}

	/** The UTF-8 byte offset of the last `needle` in `text`, or -1 when there is none. */
	public static function byteOfLast(text:String, needle:String):Int {
		var at = text.findLast(needle);
		return at == null ? -1 : text.slice(text.startIndex(), at).byteLength();
	}

	/** How many UTF-16 code units `text` takes, as LSP positions count. */
	public static function utf16Length(text:String):Int {
		var units = 0;
		for (_ in text.utf16Units())
			units++;
		return units;
	}

	/** The LSP character of the first `needle` in the line `text`, or -1 when there is none. */
	public static function utf16Of(text:String, needle:String):Int {
		var at = text.find(needle);
		return at == null ? -1 : utf16Length(text.slice(text.startIndex(), at));
	}

	/** The LSP character of the last `needle` in the line `text`, or -1 when there is none. */
	public static function utf16OfLast(text:String, needle:String):Int {
		var at = text.findLast(needle);
		return at == null ? -1 : utf16Length(text.slice(text.startIndex(), at));
	}

	/** The first `count` code points of `text`, or all of a shorter one. */
	static function head(text:String, count:Int):String {
		var end = text.startIndex();
		while (count-- > 0 && end.isBefore(text.endIndex()))
			end = text.indexAfter(end);
		return text.slice(text.startIndex(), end);
	}

	public static function request(protocol:LspProtocol, message:String):Dynamic {
		var responses = protocol.handle(message);
		if (responses.length != 1)
			throw 'Expected one LSP response to ${head(message, 200)}, got ${responses.length}; after the first: ${head(responses.slice(1).join(" | "), 1200)}';
		var result:Dynamic = DynamicJson.parse(responses[0]);
		if (result.error != null)
			throw result.error.message;
		return result;
	}

	public static function watchedFileMessage(uri:String, type:Int):String
		return DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeWatchedFiles",
			params: {changes: [{uri: uri, type: type}]}
		});

	public static function workspaceFolderChange(added:Array<Dynamic>, removed:Array<Dynamic>):String
		return DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeWorkspaceFolders",
			params: {event: {added: added, removed: removed}}
		});

	public static function documentChangeMessage(uri:String, version:Int, source:String):String
		return DynamicJson.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: version}, contentChanges: [{text: source}]}
		});

	public static function definitionTargets(protocol:LspProtocol, uri:String, document:LspDocument, symbol:String,
			id:Int,
			expectedUri:String):Bool {
		var responses = protocol.handle(DynamicJson.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: document.position(ByteOffset.of(byteOf(document.source, symbol) + 2))
			}
		}));
		if (responses.length != 1)
			return false;
		var response:Dynamic = DynamicJson.parse(responses[0]);
		return response.error == null && response.result != null && response.result.uri == expectedUri;
	}

	public static function hasSemanticToken(raw:Dynamic, expectedLine:Int, expectedCharacter:Int, expectedType:Int,
			expectedModifiers:Int):Bool {
		var data:Array<Int> = cast raw, line = 0, character = 0, index = 0;
		while (index < data.length) {
			line += data[index];
			character = data[index] == 0 ? character + data[index + 1] : data[index + 1];
			if (line == expectedLine && character == expectedCharacter && data[index + 3] == expectedType
				&& data[index + 4] == expectedModifiers)
				return true;
			index += 5;
		}
		return false;
	}

	public static function semanticTokenLength(raw:Dynamic, expectedLine:Int, expectedCharacter:Int,
			expectedType:Int):Int {
		var data:Array<Int> = cast raw, line = 0, character = 0, index = 0;
		while (index < data.length) {
			line += data[index];
			character = data[index] == 0 ? character + data[index + 1] : data[index + 1];
			if (line == expectedLine && character == expectedCharacter && data[index + 3] == expectedType)
				return data[index + 2];
			index += 5;
		}
		return -1;
	}

	public static function applyLspEdit(document:LspDocument, edit:Dynamic):String {
		var start = document.offset(edit.range.start.line, edit.range.start.character),
			end = document.offset(edit.range.end.line, edit.range.end.character);
		return document.snapshot.slice(0, start.toInt()) + edit.newText + document.snapshot.slice(end.toInt(),
			document.snapshot.byteLength);
	}

	public static function selectionDepth(value:Dynamic):Int {
		var depth = 0;
		while (value != null) {
			depth++;
			value = DynamicAccess.field(value, "parent");
		}
		return depth;
	}

	public static function applySemanticEdits(original:Dynamic, rawEdits:Dynamic):Array<Int> {
		var result:Array<Int> = cast original;
		result = result.copy();
		for (edit in cast(rawEdits, Array<Dynamic>)) {
			var replacement:Array<Int> = cast edit.data;
			result.splice(edit.start, edit.deleteCount);
			for (index in 0...replacement.length)
				result.insert(edit.start + index, replacement[index]);
		}
		return result;
	}

	public static function sameInts(left:Array<Int>, rawRight:Dynamic):Bool {
		var right:Array<Int> = cast rawRight;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

}
