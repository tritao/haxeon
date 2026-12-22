import compiler.core.CancellationToken;
import compiler.core.Paths;
import compiler.service.LanguageService;
import compiler.service.LanguageService.CompletionItem;
import editor.lsp.ByteOffset;
import editor.lsp.DocumentStore;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.FileUri;
import editor.lsp.LspDispatcher;
import editor.lsp.LspProtocol;
import haxe.Json;
import haxe.io.Path;
import portable.io.FileTree;

/** Shared helpers for the split LSP tooling suites (`LspProtocolMain`, `LspRecoveryNavigationMain`, `LspWorkspaceManifestMain`). */
class LspTestSupport {
	public static function request(protocol:LspProtocol, message:String):Dynamic {
		var responses = protocol.handle(message);
		if (responses.length != 1)
			throw 'Expected one LSP response to ${message.substr(0, 200)}, got ${responses.length}; after the first: ${responses.slice(1).join(" | ").substr(0, 1200)}';
		var result:Dynamic = Json.parse(responses[0]);
		if (result.error != null)
			throw result.error.message;
		return result;
	}

	public static function watchedFileMessage(uri:String, type:Int):String
		return Json.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeWatchedFiles",
			params: {changes: [{uri: uri, type: type}]}
		});

	public static function workspaceFolderChange(added:Array<Dynamic>, removed:Array<Dynamic>):String
		return Json.stringify({
			jsonrpc: "2.0",
			method: "workspace/didChangeWorkspaceFolders",
			params: {event: {added: added, removed: removed}}
		});

	public static function documentChangeMessage(uri:String, version:Int, source:String):String
		return Json.stringify({
			jsonrpc: "2.0",
			method: "textDocument/didChange",
			params: {textDocument: {uri: uri, version: version}, contentChanges: [{text: source}]}
		});

	public static function definitionTargets(protocol:LspProtocol, uri:String, document:LspDocument, symbol:String,
			id:Int,
			expectedUri:String):Bool {
		var responses = protocol.handle(Json.stringify({
			jsonrpc: "2.0",
			id: id,
			method: "textDocument/definition",
			params: {
				textDocument: {uri: uri},
				position: document.position(ByteOffset.of(document.source.indexOf(symbol) + 2))
			}
		}));
		if (responses.length != 1)
			return false;
		var response:Dynamic = Json.parse(responses[0]);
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
			value = Reflect.field(value, "parent");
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
