package editor.lsp;

import build.execution.CompilerClient;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceFile;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.ServedDiagnostic;
import compiler.driver.CompilerServerProtocol.SourceOverlay;
import editor.lsp.ProjectWorkspace.HaxeProjectConfiguration;
import sys.FileSystem;

/**
 * The warm sessions `haxeon check` keeps, in which the language server analyses for diagnostics (ADR 0003, decision 9): the
 * project's compile server types the program as the check does, from what the check and the edits before left typed, and the
 * editor's unsaved text goes with each request as overlays the session drops when the analysis ends
 * (`CompilerSession.withOverlays`), so a check or build after it reads the files on disk. Only a server that runs is reached,
 * through the link its last check left (`CompilerClient.checkSessionLink`): the language server never starts one.
 *
 * The editor's own compiler still answers what reads semantic models (hover, completion, navigation, symbols, semantic tokens,
 * code actions, pull diagnostics): the modules a check parses keep no tokens to build them from. A configuration whose package
 * requires its documentation is analysed in the editor too, as the missing-documentation diagnostics read a semantic program.
 */
@:nullSafety(Strict)
class CheckSessions {
	/** Whether the language server analyses in check sessions at all (`haxeon lsp --no-server` turns it off). */
	final enabled:Bool;

	public function new(enabled:Bool)
		this.enabled = enabled;

	/**
	 * The diagnostics of `files` (absolute paths) from the session of `configuration`'s check, with `overlays` as the files' text
	 * for this analysis, by file; a file the session's program has not loaded is missing, and the editor analyses it itself. Null
	 * when no session serves the configuration: none is linked, the link is older than the project's manifest (it describes a
	 * check of an earlier configuration), the server is gone, the request is too large to send, or `token` was cancelled while the
	 * server had not answered.
	 */
	public function analyze(configuration:HaxeProjectConfiguration, files:Array<String>, overlays:Array<SourceOverlay>,
			?token:CancellationToken):Null<Map<String, Array<ServedDiagnostic>>> {
		var linkPath = configuration.checkSession;
		if (!enabled || linkPath == null || configuration.documentedPackage != null || files.length == 0)
			return null;
		var size = 0;
		for (overlay in overlays)
			size += overlay.text.length;
		if (size * 4 > CompilerServerProtocol.MAX_REQUEST_BYTES)
			return null;
		try {
			if (!FileSystem.exists(linkPath)
				|| FileSystem.stat(linkPath).mtime.getTime() < FileSystem.stat(configuration.file).mtime.getTime())
				return null;
		} catch (_:Dynamic) {
			return null;
		}
		var link = CompilerClient.checkSessionLink(linkPath);
		return link == null ? null : CompilerClient.analyzeInCheckSession(link, {files: files, overlays: overlays},
			token);
	}

	/**
	 * `served` as diagnostics in `source`, the editor's text of the file, which is the text the session analysed: the overlay sent
	 * for an open document, and the file's on disk otherwise. A span past the text's end is clamped to it.
	 */
	public static function diagnostics(source:SourceFile, served:Array<ServedDiagnostic>):Array<Diagnostic> {
		var length = source.text.length;
		return [for (diagnostic in served) {
			var start = clamp(diagnostic.start, length), end = clamp(diagnostic.end, length);
			var code:DiagnosticCode = cast diagnostic.code;
			new Diagnostic(code, diagnostic.message, source.span(start, end < start ? start : end),
				diagnostic.severity == "Warning" ? DiagnosticSeverity.Warning : DiagnosticSeverity.Error);
		}];
	}

	static inline function clamp(offset:Int, length:Int):Int
		return offset < 0 ? 0 : offset > length ? length : offset;
}
