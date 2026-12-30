package editor.lsp;

#if !wasm
import platform.HostFiles;
import build.execution.CompilerClient;
import build.execution.CompilerClient.CheckSessionLink;
#end
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQuery;
import compiler.driver.CompilerServerProtocol.FileLint;
import compiler.driver.CompilerServerProtocol.ServedDiagnostic;
import compiler.driver.CompilerServerProtocol.SourceOverlay;
import lint.ModuleLint.ModuleFinding;
import workspace.ProjectWorkspace.HaxeProjectConfiguration;

/**
 * The warm sessions `haxeon check` keeps, in which the language server analyses for its background, pulled and workspace
 * diagnostics and answers its queries of the typed program (ADR 0003, decision 9): those of one file (hover, completion,
 * definitions and type definitions, document symbols, signature help, highlights, semantic tokens, code actions, inlay hints) and
 * those of the program (references, implementations, rename, workspace symbols, call and type hierarchies). The project's compile
 * server types the program as the check does, from what the check and the edits before left typed, and the editor's unsaved text
 * goes with each request as overlays the session drops when the request ends (`CompilerSession.withOverlays`), so a check or
 * build after it reads the files on disk. A query's semantic models are made in the session for the modules it reads
 * (`compiler.semantic.EditorModels`): a check makes none. Only a server that runs is reached, through the link its last check left
 * (`CompilerClient.checkSessionLink`): the language server never starts one.
 *
 * The editor's own compiler answers what a session does not serve (a file outside its program, a cancelled request), and
 * everything under `haxeon lsp --no-server`; it is given the workspace and the open documents only then
 * (`LspProtocol.localService`), so while a session serves it holds nothing. The features that only read syntax (folding,
 * selection ranges, formatting, document links) need neither: they read the document's text (`compiler.service.SyntaxFeatures`).
 * What a session refuses to answer (a rename of a program that does not type, a hierarchy item it no longer knows) the editor
 * reports as refused instead. The check of a package that requires its documentation has the session
 * report its missing documentation too, as the check does.
 */
class CheckSessions {
	/** Whether the language server analyses in check sessions at all (`haxeon lsp --no-server` turns it off). */
	final enabled:Bool;

	public function new(enabled:Bool)
		this.enabled = enabled;

	/**
	 * The diagnostics of `files` (absolute paths) from the session of `configuration`'s check, with `overlays` as the files' text
	 * for this analysis, by file, with what the rules `lint` names find (`findings`) and the missing documentation of a package that requires it; a file the session's program has
	 * not loaded is missing, and the editor analyses it itself. Null when no session serves the configuration (`link`) or when
	 * `token` was cancelled while the server had not answered.
	 */
	public function analyze(configuration:HaxeProjectConfiguration, files:Array<String>, overlays:Array<SourceOverlay>,
			lint:Array<FileLint>, ?token:CancellationToken):Null<Map<String, Array<ServedDiagnostic>>> {
		#if wasm
		return null;
		#else
		if (files.length == 0)
			return null;
		var link = link(configuration, overlays);
		return link == null ? null : CompilerClient.analyzeInCheckSession(link,
			{files: files, overlays: overlays, lint: lint}, token);
		#end
	}

	/**
	 * The session's answer to `query` (`CompilerServerProtocol.EditorQueryKind`) of a file of `configuration`
	 * (`CompilerServerProtocol.Query`): what its check typed, with the query's overlays as the files' text for that query, and the
	 * semantic models it reads made in the session (`compiler.semantic.EditorModels`). Null when no session serves the
	 * configuration (`link`) or `token` was cancelled first; an answer whose `loaded` is false says the session's program has not
	 * loaded the file. Either way the editor answers the query itself.
	 */
	public function query(configuration:HaxeProjectConfiguration, query:EditorQuery,
			?token:CancellationToken):Null<EditorAnswer> {
		#if wasm
		return null;
		#else
		var link = link(configuration, query.overlays);
		return link == null ? null : CompilerClient.queryInCheckSession(link, query, token);
		#end
	}

	#if !wasm
	/**
	 * The session of `configuration`'s check, or null when none serves it: sessions are off, none is linked, the link is older
	 * than the project's manifest (it describes a check of an earlier configuration), or `overlays` are too large to send. The
	 * server the link names may still be gone, which the request finds.
	 */
	function link(configuration:HaxeProjectConfiguration, overlays:Array<SourceOverlay>):Null<CheckSessionLink> {
		var linkPath = configuration.checkSession;
		if (!enabled || linkPath == null)
			return null;
		var size = 0;
		for (overlay in overlays)
			size += overlay.text.byteLength();
		if (size * 4 > CompilerServerProtocol.MAX_REQUEST_BYTES)
			return null;
		try {
			if (!HostFiles.exists(linkPath)
				|| HostFiles.status(linkPath).modifiedMilliseconds
				< HostFiles.status(configuration.file).modifiedMilliseconds)
				return null;
		} catch (_:Exception) {
			return null;
		}
		return CompilerClient.checkSessionLink(linkPath);
	}
	#end

	/**
	 * `served` as diagnostics in `source`, the editor's text of the file, which is the text the session analysed: the overlay sent
	 * for an open document, and the file's on disk otherwise. A span past the text's end is clamped to it.
	 */
	public static function diagnostics(source:SourceFile, served:Array<ServedDiagnostic>):Array<Diagnostic> {
		var length = ByteOffset.endOf(source);
		return [for (diagnostic in served) if (diagnostic.severity != CompilerServerProtocol.LINT_SEVERITY) {
			var start = ByteOffset.of(diagnostic.start).clamp(length),
				end = ByteOffset.max(start, ByteOffset.of(diagnostic.end).clamp(length));
			var code:DiagnosticCode = cast diagnostic.code;
			new Diagnostic(code, diagnostic.message, source.span(start.toInt(), end.toInt()),
				diagnostic.severity == "Warning" ? DiagnosticSeverity.Warning : DiagnosticSeverity.Error);
		}];
	}

	/** The lint findings among `served` (`EditorAnalysis.lint`). */
	public static function findings(served:Array<ServedDiagnostic>):Array<ModuleFinding>
		return [
			for (item in served)
				if (item.severity == CompilerServerProtocol.LINT_SEVERITY)
				{
					rule: item.code,
					start: item.start,
					end: item.end,
					message: item.message
				}
		];
}
