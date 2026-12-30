package editor.lsp;

import compiler.core.DynamicJson;
import compiler.service.LanguageServiceReferences;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspSyntax.SyntaxProjects;
import runtime.DynamicAccess;
import std.thread.Mutex;
import workspace.FileUri;

/**
 * The colors of a document whose program is not analysed yet, which takes seconds for a large one: read off its text alone, as it
 * was opened, and answered by the thread that reads the editor's messages while the worker analyses. The editor is asked to ask
 * again (`workspace/semanticTokens/refresh`) once the document is analysed, so only an editor that can is given them.
 *
 * What a text alone does not tell (whether `Name(...)` makes an object or an enum's value) is left out, and stays as the editor's
 * grammar colors it. Once the server answered for an analysed document, every document waits for its analysis.
 */
@:allow(editor.lsp)
class ColdColors {
	final mutex = new Mutex();

	/** The documents opened and not edited since, by URI, while the server is cold. */
	final texts:Map<String, LspDocument> = [];

	/** The documents given colors of their text alone, by URI, whose analysis the editor is to be told of. */
	final awaited:Map<String, Bool> = [];

	/** Whether colors are answered here: the editor takes a refresh, and nothing is analysed yet. */
	var cold = false;

	/** Whether the editor colors words, literals and comments itself (`SemanticTokenEncoder`). */
	var augments = false;

	/** The projects as `initialize` found them, whose defines decide a document's conditional branches. */
	var projects = new SyntaxProjects(0, [], []);

	function new() {}

	/** The editor takes a refresh of its colors (`refreshes`), and colors the syntax itself (`augments`), as `initialize` says. */
	function configure(refreshes:Bool, augments:Bool, projects:SyntaxProjects):Void {
		mutex.acquire();
		cold = refreshes;
		this.augments = augments;
		this.projects = projects;
		mutex.release();
	}

	/** Follows notification `method`: a document opened can be answered for until it is edited or closed. */
	function follow(method:Null<String>, message:Dynamic):Void {
		if (method != "textDocument/didOpen" && method != "textDocument/didChange" && method != "textDocument/didClose")
			return;
		var params:Dynamic = DynamicAccess.field(message, "params"),
			textDocument:Dynamic = params == null ? null : DynamicAccess.field(params, "textDocument"),
			rawUri:Dynamic = textDocument == null ? null : DynamicAccess.field(textDocument, "uri"),
			rawText:Dynamic = textDocument == null ? null : DynamicAccess.field(textDocument, "text");
		if (!(rawUri is String))
			return;
		var uri:String = cast rawUri;
		mutex.acquire();
		texts.remove(uri);
		if (method == "textDocument/didClose")
			awaited.remove(uri);
		else if (cold && method == "textDocument/didOpen" && (rawText is String) && uri.endsWith(".hx"))
			texts.set(uri, new LspDocument(uri, FileUri.toPath(uri), 0, cast rawText));
		mutex.release();
	}

	/** The answer to `request`, which asks for semantic tokens, or null when its document is to be analysed first. */
	function answer(method:String, request:Dynamic):Null<String> {
		var params:Dynamic = DynamicAccess.field(request, "params"),
			textDocument:Dynamic = params == null ? null : DynamicAccess.field(params, "textDocument"),
			rawUri:Dynamic = textDocument == null ? null : DynamicAccess.field(textDocument, "uri");
		if (!(rawUri is String))
			return null;
		var uri:String = cast rawUri;
		mutex.acquire();
		var document = cold ? texts.get(uri) : null, augments = this.augments, projects = this.projects;
		mutex.release();
		if (document == null)
			return null;
		var data:Null<Array<Int>> = try {
			var start = 0, end = document.snapshot.byteLength;
			if (method == "textDocument/semanticTokens/range") {
				var range = LspProtocol.required(params, "range");
				start = LspProtocol.positionOffset(document, LspProtocol.required(range, "start")).toInt();
				end = LspProtocol.positionOffset(document, LspProtocol.required(range, "end")).toInt();
			}
			encoded(document, augments, projects.expectedDefines(document.path) ?? LspSyntax.definesOf(null), start,
				end);
		} catch (_:Exception) null;
		if (data == null)
			return null;
		mutex.acquire();
		// Edited or analysed meanwhile: answered by the worker, as every later request is.
		var given = cold && texts.get(uri) == document;
		if (given)
			awaited.set(uri, true);
		mutex.release();
		return given ? LspProtocol.response(DynamicAccess.field(request, "id"), {data: data}) : null;
	}

	/** Whether the document at `uri` was given colors of its text alone, and none of its analysis yet. */
	function awaits(uri:String):Bool {
		mutex.acquire();
		var found = awaited.exists(uri);
		mutex.release();
		return found;
	}

	/** The server answers for analysed documents from now on. Returns whether the editor is to ask for its colors again. */
	function analysed():Bool {
		mutex.acquire();
		var waiting = awaited.keys().hasNext();
		cold = false;
		texts.clear();
		awaited.clear();
		mutex.release();
		return waiting;
	}

	/** The tokens of `document` that touch `from` to `to`, as LSP encodes them. */
	static function encoded(document:LspDocument, augments:Bool, defines:Map<String, String>, from:Int,
			to:Int):Array<Int> {
		var file = document.snapshot,
			// The branches of other defines are blanked, as they are for the analysis: the lexer takes no `#`.
			tokens = new Lexer(file, ConditionalCompilation.process(file, defines, false).text).tokenizeTable(),
			encoder = new SemanticTokenEncoder(file, augments),
			comments = augments ? [] : LanguageServiceReferences.commentSpans(file, from, to),
			nextComment = 0,
			properties:Map<String, Bool> = [],
			depth = 0;
		function add(start:Int, end:Int, type:String):Void {
			var part = start;
			for (position in start...end)
				if (file.bytes.get(position) == "\n".code) {
					encoder.add(part, position, type, []);
					part = position + 1;
				}
			encoder.add(part, end, type, []);
		}
		// The names a type declares are its fields': a variable's declaration is deeper, in a body.
		for (row in 0...tokens.length - 1)
			switch tokens.kind(TokenId.ofRow(row)) {
				case LeftBrace:
					depth++;
				case RightBrace:
					depth--;
				case Var | Final if (depth == 1 && tokens.kind(TokenId.ofRow(row + 1)) == Identifier):
					properties.set(tokens.text(TokenId.ofRow(row + 1)), true);
				default:
			}
		for (row in 0...tokens.length) {
			var id = TokenId.ofRow(row), start = tokens.start(id), end = tokens.end(id), kind = tokens.kind(id);
			if (start >= to)
				break;
			if (kind == Eof || end <= from || (row > 0 && tokens.startsGreaterEqual(TokenId.ofRow(row - 1))))
				continue;
			while (nextComment < comments.length && comments[nextComment].start < start) {
				add(comments[nextComment].start, comments[nextComment].end, "comment");
				nextComment++;
			}
			var type = kind == Identifier ? LanguageServiceReferences.nameType(tokens, row, properties)
				: LanguageServiceReferences.lexicalType(kind);
			if (type != null)
				add(start, tokens.startsGreaterEqual(id) ? tokens.end(TokenId.ofRow(row + 1)) : end, type);
		}
		while (nextComment < comments.length) {
			add(comments[nextComment].start, comments[nextComment].end, "comment");
			nextComment++;
		}
		return encoder.data;
	}
}
