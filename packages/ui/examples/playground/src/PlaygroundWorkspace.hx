import EditorCommands;
import LspClient;
import LspModels.DiagnosticLevel;
import LspModels.LspDiagnostic;
import LspModels.LspPositionCodec;
import LspModels.LspWorkspaceTextEdit;
import PlaygroundFile;
import PlaygroundFile.HistorySnapshot;
import PlaygroundFile.WorkspaceProblem;
import Samples.PlaygroundSample;
import Samples.SampleFile;
import SyntaxHighlighter.SemanticTokenSpan;
import haxeon.editor.TextDocument;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** Diff produced when replacing workspace files (e.g. switching samples or loading a shared snippet). */
struct WorkspaceFileDiff {
	public final closed:Array<PlaygroundFile>;
	public final added:Array<PlaygroundFile>;
	public final updated:Array<PlaygroundFile>;
}

/**
 * Owns playground workspace file tabs, sample loading, selection, shared payload
 * encoding/decoding, workspace problem aggregation, and unified per-file undo/redo history.
 */
class PlaygroundWorkspace implements Observable {
	public var sampleId:String;
	public var files:Array<PlaygroundFile> = [];
	public var activeFileIndex:Int = 0;
	public var filesRevision:Int = 1;
	public var selectionStart:Int = 0;
	public var selectionEnd:Int = 0;
	public var controlledSelection:Null<TextSelection> = null;
	public var diagnosticsRevision:Int = 0;

	@:unobservable var nextCustomModuleNumber:Int = 1;

	public function new(initialSample:PlaygroundSample) {
		sampleId = initialSample.id;
		files = [for (f in initialSample.files) PlaygroundFile(f.path, f.code)];
		if (files.length == 0)
			files.push(PlaygroundFile("Main.hx", "function main():Void {}\n"));
	}

	/** Currently visible source file tab. */
	public function activeFile():PlaygroundFile {
		final idx = activeFileIndex.max(0).min(files.length - 1);
		return files[idx];
	}

	/** Currently visible `TextDocument`. */
	public function activeDocument():TextDocument
		return activeFile().document;

	/** Diagnostics belonging to the currently visible file (for gutter dots & squiggles). */
	public function activeDiagnostics():Array<LspDiagnostic>
		return activeFile().diagnostics;

	/** Semantic tokens belonging to the currently visible file. */
	public function activeSemanticTokens():Array<SemanticTokenSpan>
		return activeFile().semanticTokens;

	public function activeSemanticRevision():Int
		return activeFile().semanticRevision;

	/** Current 0-based active line for the gutter and status bar. */
	public function activeLine():Int {
		final doc = activeDocument();
		final caret = selectionEnd.max(0).min(doc.codepointCount);
		return doc.paragraphIndexAtOffset(caret);
	}

	/** Current 1-based `(line, col)` for the status bar. */
	public function cursorLineColumn():{line:Int, col:Int} {
		final pos = LspPositionCodec.fromOffset(activeDocument(), selectionEnd);
		return {line: pos.line + 1, col: pos.character + 1};
	}

	/** Aggregates diagnostics across all open workspace tabs. */
	public function allProblems():Array<WorkspaceProblem> {
		final out:Array<WorkspaceProblem> = [];
		for (i in 0...files.length) {
			final f = files[i];
			for (d in f.diagnostics)
				out.push(WorkspaceProblem(i, f.path, d));
		}
		return out;
	}

	public function totalDiagnosticCount():Int {
		var count = 0;
		for (f in files)
			count += f.diagnostics.length;
		return count;
	}

	public function errorCount():Int {
		var count = 0;
		for (f in files)
			for (d in f.diagnostics)
				if (d.severity == Error)
					count++;
		return count;
	}

	public function warningCount():Int {
		var count = 0;
		for (f in files)
			for (d in f.diagnostics)
				if (d.severity == Warning)
					count++;
		return count;
	}

	public function findFileIndex(path:String):Int {
		for (i in 0...files.length)
			if (files[i].path == path)
				return i;
		return -1;
	}

	public function findFileByPath(path:String):Null<PlaygroundFile> {
		final idx = findFileIndex(path);
		return idx >= 0 ? files[idx] : null;
	}

	public function findFileIndexByUri(uri:String):Int {
		for (i in 0...files.length)
			if (files[i].uri() == uri)
				return i;
		return -1;
	}

	public function findFileByUri(uri:String):Null<PlaygroundFile> {
		final idx = findFileIndexByUri(uri);
		return idx >= 0 ? files[idx] : null;
	}

	/** Encodes editable workspace files as a JSON list for worker sync, compile, and URL sharing. */
	public function encodeFilesList():JsonValue {
		final items:Array<JsonValue> = [];
		for (f in files) {
			if (f.readOnly)
				continue;
			items.push(Object(JsonObject.of([
				JsonField("path", Text(f.path)),
				JsonField("text", Text(f.document.text))
			])));
		}
		return List(items);
	}

	/** Builds the outbound bridge payload used by the host page to encode a `#code=` share URL. */
	public function encodeSharePayload():JsonValue {
		return Object(JsonObject.of([
			JsonField("type", Text("share")),
			JsonField("sampleId", Text(sampleId)),
			JsonField("files", encodeFilesList())
		]));
	}

	/** Decodes a `loadShared` bridge payload received from a `#code=` URL hash. */
	public static function decodeSharedPayload(msg:JsonObject):Null<{sampleId:String, files:Array<SampleFile>}> {
		final rawFiles = msg.array("files");
		if (rawFiles == null || rawFiles.length == 0)
			return null;
		final next:Array<SampleFile> = [];
		for (entry in rawFiles) {
			final o = entry.asObject();
			if (o == null)
				continue;
			final path = o.string("path") ?? "";
			final text = o.string("text") ?? "";
			if (!path.isEmpty())
				next.push(SampleFile(path, text));
		}
		if (next.length == 0)
			return null;
		return {
			sampleId: msg.string("sampleId") ?? "structs",
			files: next
		};
	}

	/** Switches the active file tab, saving and restoring per-tab selection. */
	public function switchTab(index:Int):Bool {
		if (index < 0 || index >= files.length || index == activeFileIndex)
			return false;
		final prev = activeFile();
		prev.selectionStart = selectionStart;
		prev.selectionEnd = selectionEnd;
		activeFileIndex = index;
		final next = activeFile();
		selectionStart = next.selectionStart.max(0).min(next.document.codepointCount);
		selectionEnd = next.selectionEnd.max(0).min(next.document.codepointCount);
		controlledSelection = TextSelection(selectionStart, selectionEnd);
		return true;
	}

	/** Appends a new editable `HelperN.hx` module tab and returns it. */
	public function addFileTab():PlaygroundFile {
		var moduleName = 'Helper$nextCustomModuleNumber';
		while (findFileIndex('$moduleName.hx') >= 0) {
			nextCustomModuleNumber++;
			moduleName = 'Helper$nextCustomModuleNumber';
		}
		nextCustomModuleNumber++;
		final path = '$moduleName.hx';
		final starter = 'function greet(name:String):String\n\treturn \'Hello from $moduleName, $$name!\';\n';
		final file = PlaygroundFile(path, starter);
		final nextFiles = files.copy();
		nextFiles.push(file);
		files = nextFiles;
		filesRevision++;
		return file;
	}

	/** Removes a secondary file tab (`Main.hx` stays open) and returns the closed file, or null. */
	public function removeFileTab(index:Int):Null<PlaygroundFile> {
		if (index <= 0 || index >= files.length)
			return null;
		final closing = files[index];
		final nextFiles:Array<PlaygroundFile> = [];
		for (i in 0...files.length)
			if (i != index)
				nextFiles.push(files[i]);
		files = nextFiles;
		filesRevision++;
		if (activeFileIndex >= files.length)
			activeFileIndex = files.length - 1;
		else if (activeFileIndex >= index)
			activeFileIndex = (activeFileIndex - 1).max(0);
		final cur = activeFile();
		selectionStart = cur.selectionStart.max(0).min(cur.document.codepointCount);
		selectionEnd = cur.selectionEnd.max(0).min(cur.document.codepointCount);
		controlledSelection = TextSelection(selectionStart, selectionEnd);
		diagnosticsRevision++;
		return closing;
	}

	/** Replaces all workspace files with a sample or shared snippet and returns the LSP file diff. */
	public function replaceFiles(nextSampleId:String, nextSampleFiles:Array<SampleFile>):WorkspaceFileDiff {
		final prevFiles = files;
		sampleId = nextSampleId;
		final next:Array<PlaygroundFile> = [];
		for (sf in nextSampleFiles) {
			final f = PlaygroundFile(sf.path, sf.code);
			for (old in prevFiles) {
				if (old.path == sf.path) {
					f.version = old.version + 1;
					break;
				}
			}
			next.push(f);
		}
		if (next.length == 0)
			next.push(PlaygroundFile("Main.hx", "function main():Void {}\n"));
		files = next;
		activeFileIndex = 0;
		filesRevision++;
		selectionStart = 0;
		selectionEnd = 0;
		controlledSelection = TextSelection(0, 0);
		diagnosticsRevision++;

		final closed:Array<PlaygroundFile> = [];
		final added:Array<PlaygroundFile> = [];
		final updated:Array<PlaygroundFile> = [];
		for (old in prevFiles) {
			if (!old.readOnly && findFileIndex(old.path) < 0)
				closed.push(old);
		}
		for (f in files) {
			var existed = false;
			for (old in prevFiles) {
				if (old.path == f.path) {
					existed = true;
					break;
				}
			}
			if (existed)
				updated.push(f);
			else
				added.push(f);
		}
		return WorkspaceFileDiff(closed, added, updated);
	}

	/** Opens a read-only stdlib file tab if not already present, returning its tab index. */
	public function openReadOnlyFile(uri:String, path:String, text:String):Int {
		var idx = findFileIndexByUri(uri);
		if (idx < 0) {
			final file = PlaygroundFile(path, text, true, uri);
			final nextFiles = files.copy();
			nextFiles.push(file);
			files = nextFiles;
			filesRevision++;
			idx = files.length - 1;
		}
		return idx;
	}

	/** Sets selection (optionally controlled so `TextField` syncs its internal caret). */
	public function setSelection(start:Int, end:Int, controlled:Bool = false):Void {
		final doc = activeDocument();
		final nextS = start.max(0).min(doc.codepointCount);
		final nextE = end.max(0).min(doc.codepointCount);
		selectionStart = nextS;
		selectionEnd = nextE;
		if (controlled)
			controlledSelection = TextSelection(nextS, nextE);
	}

	/** Applies an editor command result and records an undo snapshot when text changed. */
	public function applyCommandResult(prevAnchor:Int, prevFocus:Int,
			next:Null<EditorCommands.CommandSelection>):{
				applied:Bool,
				edited:Bool
			} {
		if (next == null)
			return {applied: false, edited: false};
		final active = activeFile();
		if (active.document.text != active.lastCommittedText) {
			active.recordUndoBeforeEdit(prevAnchor, prevFocus);
			active.commitCurrentText();
			selectionStart = next.anchor;
			selectionEnd = next.focus;
			controlledSelection = TextSelection(next.anchor, next.focus);
			return {applied: true, edited: true};
		}
		selectionStart = next.anchor;
		selectionEnd = next.focus;
		controlledSelection = TextSelection(next.anchor, next.focus);
		active.selectionStart = next.anchor;
		active.selectionEnd = next.focus;
		return {applied: true, edited: false};
	}

	/** Records an undo snapshot before a `TextField`-driven edit. */
	public function recordTextFieldEdit(prevAnchor:Int, prevFocus:Int):Bool {
		final active = activeFile();
		if (active.readOnly)
			return false;
		active.recordUndoBeforeEdit(prevAnchor, prevFocus);
		active.commitCurrentText();
		return true;
	}

	/** Unified Undo across typing, IDE commands, formatting, and completion acceptance. */
	public function undo():Bool {
		final active = activeFile();
		if (active.readOnly || active.undoStack.length == 0)
			return false;
		final snap = active.undoStack.pop();
		if (snap == null)
			return false;
		active.redoStack.push(HistorySnapshot(active.document.text, selectionStart, selectionEnd));
		active.document.replace(0, active.document.codepointCount, snap.text);
		active.commitCurrentText();
		setSelection(snap.selectionStart, snap.selectionEnd, true);
		return true;
	}

	/** Unified Redo across typing, IDE commands, formatting, and completion acceptance. */
	public function redo():Bool {
		final active = activeFile();
		if (active.readOnly || active.redoStack.length == 0)
			return false;
		final snap = active.redoStack.pop();
		if (snap == null)
			return false;
		active.undoStack.push(HistorySnapshot(active.document.text, selectionStart, selectionEnd));
		active.document.replace(0, active.document.codepointCount, snap.text);
		active.commitCurrentText();
		setSelection(snap.selectionStart, snap.selectionEnd, true);
		return true;
	}

	/** Applies LSP formatting edits to `target`, recording undo history. */
	public function applyFormattingEdits(target:PlaygroundFile, result:JsonValue):Bool {
		final doc = target.document;
		final parsed = LspClient.decodeFormattingEdits(doc, result);
		if (parsed.length == 0)
			return false;
		target.recordUndoBeforeEdit(selectionStart, selectionEnd);
		parsed.sort((a, b) -> b.start - a.start);
		for (e in parsed)
			doc.replace(e.start, e.end, e.newText);
		target.commitCurrentText();
		if (target == activeFile())
			setSelection(selectionEnd, selectionEnd, true);
		return true;
	}

	/** Applies a batch of workspace text edits (e.g. code action or rename), notifying `onFileChanged` per file. */
	public function applyWorkspaceEdits(edits:Array<LspWorkspaceTextEdit>,
			onFileChanged:(PlaygroundFile) -> Void):Int {
		if (edits.length == 0)
			return 0;
		final byUri:Map<String, Array<LspWorkspaceTextEdit>> = [];
		for (e in edits) {
			var list = byUri.get(e.uri);
			if (list == null) {
				list = [];
				byUri.set(e.uri, list);
			}
			list.push(e);
		}
		var totalEdits = 0;
		final active = activeFile();
		for (uri => list in byUri) {
			final target = findFileByUri(uri);
			if (target == null || target.readOnly)
				continue;
			target.recordUndoBeforeEdit(target == active ? selectionStart : target.selectionStart,
				target == active ? selectionEnd : target.selectionEnd);
			list.sort((a, b) -> {
				if (a.start != b.start)
					return b.start - a.start;
				return b.end - a.end;
			});
			final doc = target.document;
			for (e in list) {
				final s = e.start.max(0).min(doc.codepointCount);
				final en = e.end.max(s).min(doc.codepointCount);
				doc.replace(s, en, e.newText);
				totalEdits++;
			}
			target.commitCurrentText();
			target.version++;
			onFileChanged(target);
			if (target == active)
				setSelection(selectionEnd, selectionEnd, true);
		}
		return totalEdits;
	}
}
