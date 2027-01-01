package editor.lsp;

import compiler.backend.BackendTargets;
import compiler.core.CancellationToken;
import compiler.core.DiskFiles;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.Source.SourceSpan;
import compiler.service.SyntaxFeatures;
import editor.lsp.DocumentStore.LspDocument;
import editor.lsp.LspWire.LspJson;
import editor.lsp.LspWire.LspRange;
import std.collections.ReadonlyArray;
import std.json.JsonValue;
import workspace.EditorSources;
import workspace.ProjectWorkspace.HaxeProjectConfiguration;

/**
 * What the syntax lane (`LspSyntaxLane`) knows of the workspace's projects: the configurations as the compiler's worker last had
 * them. Never changed once made, so the lane reads it while the worker goes on.
 */
class SyntaxProjects {
	/** The last message that changes the projects or opens a document (`LspDispatcher`) that this has. */
	public final sequence:Int;

	/** The defines of each open document's configuration, by `Paths.key`. */
	final documents:Map<String, Map<String, String>>;

	final configurations:ReadonlyArray<HaxeProjectConfiguration>;

	public function new(sequence:Int, documents:Map<String, Map<String, String>>,
			configurations:ReadonlyArray<HaxeProjectConfiguration>) {
		this.sequence = sequence;
		this.documents = documents;
		this.configurations = configurations;
	}

	/** The defines the document at `path` has, null when it was not open yet. */
	public function definesOf(path:String):Null<Map<String, String>>
		return documents.get(Paths.key(path));

	/** The defines a document at `path` will have once it is opened, null while its projects disagree or none is loaded. */
	public function expectedDefines(path:String):Null<Map<String, String>> {
		var found:Null<HaxeProjectConfiguration> = null;
		for (configuration in configurations)
			if (configuration.owns(path)) {
				if (found != null && found.defines.join("\n") != configuration.defines.join("\n"))
					return null;
				found = configuration;
			}
		return found == null ? null : LspSyntax.definesOf(found);
	}
}

/**
 * The requests that read only one document's syntax (folding, selection ranges, formatting, document links), answered of its text
 * alone: no compiler, a session's or the editor's, loads or analyses anything for them.
 */
class LspSyntax {
	/** Whether `method` is such a request. */
	public static function answers(method:Null<String>):Bool
		return switch method {
			case "textDocument/foldingRange", "textDocument/selectionRange", "textDocument/formatting",
				"textDocument/rangeFormatting", "textDocument/documentLink": true;
			case _: false;
		}

	/**
	 * Whether the answer to `method` depends on the project of `document`: a link on its sources, and the rest on its defines
	 * where the text has conditional compilation. The formatter keeps every branch.
	 */
	public static function readsProject(method:String, document:LspDocument):Bool
		return switch method {
			case "textDocument/documentLink": true;
			case "textDocument/foldingRange", "textDocument/selectionRange": document.source.contains("#if");
			case _: false;
		}

	/** The defines that decide the conditional compilation of `configuration`'s files; null is no project's. */
	public static function definesOf(configuration:Null<HaxeProjectConfiguration>):Map<String, String> {
		var defines = configuration == null ? BackendTargets.defines("hl") : configuration.defines.copy();
		return [for (define in defines) define => "1"];
	}

	/** The result of `request` for `method` (`answers`) of `document`, compiled with `defines`. */
	public static function answer(method:String, request:JsonValue, document:LspDocument, defines:Map<String, String>,
			documents:DocumentStore, sources:EditorSources, stdlib:String, token:CancellationToken):Null<LspJson>
		return switch method {
			case "textDocument/foldingRange": LspWire.list(foldingRanges(document, defines, token));
			case "textDocument/selectionRange": LspWire.list(selectionRanges(document, request, defines, token));
			case "textDocument/formatting": LspWire.list(formatting(document, request, false, token));
			case "textDocument/rangeFormatting": LspWire.list(formatting(document, request, true, token));
			case _: LspWire.list(documentLinks(document, defines, documents, sources, stdlib, token));
		}

	static function foldingRanges(document:LspDocument, defines:Map<String, String>,
			token:CancellationToken):Array<LspJson> {
		var result:Array<LspJson> = [];
		for (fold in SyntaxFeatures.foldingRanges(document.snapshot, defines)) {
			token.check();
			var start = document.position(ByteOffset.of(fold.span.start)),
				end = document.position(ByteOffset.of(fold.span.end)),
				kind = fold.kind;
			if (start.line < end.line)
				result.push(LspWire.json(out -> out.beginObject()
					.name("startLine")
					.int(start.line)
					.name("startCharacter")
					.int(start.character)
					.name("endLine")
					.int(end.line)
					.name("endCharacter")
					.int(end.character)
					.name("kind")
					.string(kind)
					.endObject()));
		}
		return result;
	}

	static function formatting(document:LspDocument, request:JsonValue, ranged:Bool,
			token:CancellationToken):Array<LspJson> {
		token.check();
		// The editor's tabSize and insertSpaces are ignored: the project's haxeon.toml decides (ProjectFormat), so a file formats the
		// same from every editor and from `haxeon fmt`. Read fresh per request, so an edit to the setting takes effect at once.
		var params = LspWire.required(request, "params"),
			start = ByteOffset.ZERO,
			end = ByteOffset.endOf(document.snapshot);
		if (ranged) {
			var range = LspWire.required(params, "range");
			start = LspWire.positionOffset(document, LspWire.required(range, "start"));
			end = LspWire.positionOffset(document, LspWire.required(range, "end"));
		}
		var edits = SyntaxFeatures.format(document.path, document.snapshot, start.toInt(), end.toInt(),
			new compiler.formatter.ProjectFormat().forFile(document.path));
		return [for (edit in edits) editJson(document.spanRange(edit.span), edit.replacement)];
	}

	static function editJson(range:LspRange, newText:String):LspJson
		return LspWire.json(out -> {
			out.beginObject();
			LspWire.writeRange(out.name("range"), range, true);
			out.name("newText").string(newText).endObject();
		});

	static function selectionRanges(document:LspDocument, request:JsonValue, defines:Map<String, String>,
			token:CancellationToken):Array<LspJson> {
		var positions = JsonValues.items(LspWire.required(LspWire.required(request, "params"), "positions")),
			offsets:Array<Int> = [];
		for (position in positions) {
			token.check();
			offsets.push(LspWire.positionOffset(document, position).toInt());
		}
		return [
			for (spans in SyntaxFeatures.selectionRanges(document.snapshot, defines, offsets))
				selectionRange(document, spans)
		];
	}

	/** The innermost of `spans` with each of the ones around it as its `parent`; `null` without any. */
	static function selectionRange(document:LspDocument, spans:Array<SourceSpan>):LspJson {
		var ranges = [for (span in spans) document.spanRange(span)];
		return LspWire.json(out -> {
			if (ranges.length == 0) {
				out.nil();
				return;
			}
			for (index in 0...ranges.length) {
				if (index > 0)
					out.name("parent");
				out.beginObject();
				LspWire.writeRange(out.name("range"), ranges[index], true);
			}
			for (_ in ranges)
				out.endObject();
		});
	}

	static function documentLinks(document:LspDocument, defines:Map<String, String>, documents:DocumentStore,
			sources:EditorSources, stdlib:String, token:CancellationToken):Array<LspJson>
		return [for (link in SyntaxFeatures.documentLinks(document.snapshot, defines,
			module -> moduleFile(module, sources, stdlib), token))
			linkJson(document.spanRange(link.span), documents.uri(Paths.normalize(link.targetPath)), link.tooltip)];

	static function linkJson(range:LspRange, target:String, tooltip:String):LspJson
		return LspWire.json(out -> {
			out.beginObject();
			LspWire.writeRange(out.name("range"), range, true);
			out.name("target").string(target).name("tooltip").string(tooltip).endObject();
		});

	/**
	 * The file an import of `module` opens: a workspace module's or an open document's (`sources`), else the standard library's,
	 * so a link needs no compiler to have loaded it.
	 */
	static function moduleFile(module:String, sources:EditorSources, stdlib:String):Null<String> {
		var known = sources.fileOf(module);
		if (known != null)
			return known;
		var root = DiskFiles.absolutePath(stdlib),
			parts = module.split("."),
			standard = Paths.join([root].concat(parts)) + ".hx";
		return DiskFiles.exists(standard) ? standard : null;
	}
}
