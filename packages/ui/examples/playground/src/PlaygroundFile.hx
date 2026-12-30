import LspModels.LspDiagnostic;
import LspModels.LspFoldingRange;
import LspModels.LspHighlight;
import LspModels.LspInlayHint;
import PlaygroundNavigation.LspCodeLensItem;
import SyntaxHighlighter.SemanticTokenSpan;
import haxeon.editor.TextDocument;
import haxeon.ui.widgets.text.TextDecoration.TextFoldRange;

/** Active right-hand panel tab (DartPad + compiler-inspector style). */
enum PanelTab {
	Output;
	Docs;
	Ir;
	Refs;
	/** The live UI program the page runs in a frame over this panel; offered once a UI run succeeds. */
	Preview;
}

/** Saved document snapshot for unified per-file Undo/Redo across typing and IDE commands. */
struct HistorySnapshot {
	public final text:String;
	public final selectionStart:Int;
	public final selectionEnd:Int;
}

/** Problem item aggregated across all workspace files. */
struct WorkspaceProblem {
	public final fileIndex:Int;
	public final path:String;
	public final diagnostic:LspDiagnostic;
}

/** One open source file tab in the playground workspace (editable user file or frozen stdlib view). */
class PlaygroundFile {
	public final path:String;
	public final document:TextDocument;
	public final readOnly:Bool;
	public final fullUri:Null<String>;
	public var version:Int = 1;
	public var selectionStart:Int = 0;
	public var selectionEnd:Int = 0;
	public var diagnostics:Array<LspDiagnostic> = [];
	public var semanticTokens:Array<SemanticTokenSpan> = [];
	public var semanticRevision:Int = -1;
	public var highlights:Array<LspHighlight> = [];
	public var highlightsRevision:Int = -1;
	public var inlayHints:Array<LspInlayHint> = [];
	public var inlayHintsRevision:Int = -1;
	public var codeLenses:Array<LspCodeLensItem> = [];
	public var codeLensesRevision:Int = -1;
	public var foldingRanges:Array<LspFoldingRange> = [];
	public var foldingRangesRevision:Int = -1;
	public var collapsedFolds:Array<TextFoldRange> = [];
	public var collapsedFoldsRevision:Int = 0;
	public var lastCommittedText:String;
	public final undoStack:Array<HistorySnapshot> = [];
	public final redoStack:Array<HistorySnapshot> = [];

	public function new(path:String, code:String, readOnly:Bool = false, ?fullUri:String) {
		this.path = path;
		this.document = TextDocument(code);
		this.lastCommittedText = code;
		this.readOnly = readOnly;
		this.fullUri = fullUri;
		foldLeadingImports(code);
	}

	/** Collapses a leading block of 4+ import lines on open so the app code starts near the top of the editor. */
	function foldLeadingImports(code:String):Void {
		final lines = code.lines();
		if (lines.length < 5)
			return;
		var firstImport = -1;
		var lastImport = -1;
		for (line in 0...lines.length) {
			final trimmed = lines[line].trim();
			if (trimmed.isEmpty() && firstImport < 0)
				continue;
			if (trimmed.startsWith("package ") && firstImport < 0)
				continue;
			if (trimmed.startsWith("import ")) {
				if (firstImport < 0)
					firstImport = line;
				lastImport = line;
			} else {
				break;
			}
		}
		if (firstImport >= 0 && lastImport - firstImport + 1 >= 4) {
			collapsedFolds = [TextFoldRange(firstImport, lastImport)];
			collapsedFoldsRevision = 1;
		}
	}

	public function uri():String
		return fullUri ?? 'file:///workspace/src/$path';

	public function displayName():String {
		if (!readOnly)
			return path;
		final base = path.splitOnceLast("/")?.after ?? path;
		return '$base [stdlib]';
	}

	public function shortStatusName():String {
		if (!readOnly)
			return path;
		final base = path.splitOnceLast("/")?.after ?? path;
		return '$base [ro]';
	}

	public function recordUndoBeforeEdit(prevAnchor:Int, prevFocus:Int):Void {
		if (readOnly)
			return;
		undoStack.push(HistorySnapshot(lastCommittedText, prevAnchor, prevFocus));
		if (undoStack.length > 100)
			undoStack.shift();
		redoStack.truncate(0);
	}

	public function commitCurrentText():Void {
		final prev = lastCommittedText;
		final next = document.text;
		if (prev != next) {
			if (semanticTokens.length > 0)
				shiftSemanticTokensForEdit(prev, next);
			if (collapsedFolds.length > 0)
				shiftCollapsedFoldsForEdit(prev, next);
			highlights = [];
			highlightsRevision = -1;
		}
		lastCommittedText = next;
	}

	/** Returns true when a collapsed fold starts at 0-based `startLine`. */
	public function isFoldCollapsed(startLine:Int):Bool {
		for (r in collapsedFolds)
			if (r.startLine == startLine)
				return true;
		return false;
	}

	/** Toggles a folding range collapsed or expanded. Returns true if state changed. */
	public function toggleFold(range:LspFoldingRange):Bool {
		final maxLine = document.paragraphCount() - 1;
		if (range.startLine < 0 || range.startLine >= maxLine)
			return false;
		final clampedEnd = range.endLine > maxLine ? maxLine : range.endLine;
		if (clampedEnd <= range.startLine)
			return false;
		var found = false;
		final next:Array<TextFoldRange> = [];
		for (r in collapsedFolds) {
			if (r.startLine == range.startLine)
				found = true;
			else
				next.push(r);
		}
		if (!found)
			next.push(TextFoldRange(range.startLine, clampedEnd));
		next.sort((a, b) -> a.startLine != b.startLine ? a.startLine - b.startLine : b.endLine - a.endLine);
		collapsedFolds = next;
		collapsedFoldsRevision++;
		return true;
	}

	/** Removes any collapsed fold matching or overlapping `range`. Returns true if anything changed. */
	public function unfoldRange(range:TextFoldRange):Bool {
		if (collapsedFolds.length == 0)
			return false;
		final next:Array<TextFoldRange> = [];
		var removed = false;
		for (r in collapsedFolds) {
			if (r.startLine == range.startLine || (r.startLine <= range.endLine && range.startLine <= r.endLine))
				removed = true;
			else
				next.push(r);
		}
		if (!removed)
			return false;
		collapsedFolds = next;
		collapsedFoldsRevision++;
		return true;
	}

	/** Unfolds any collapsed fold whose hidden body contains 0-based `line`. */
	public function unfoldContainingLine(line:Int):Bool {
		if (collapsedFolds.length == 0)
			return false;
		final next:Array<TextFoldRange> = [];
		var removed = false;
		for (r in collapsedFolds) {
			if (r.startLine < line && line <= r.endLine)
				removed = true;
			else
				next.push(r);
		}
		if (!removed)
			return false;
		collapsedFolds = next;
		collapsedFoldsRevision++;
		return true;
	}

	/** Clamps or drops collapsed folds that fall outside the current document line count. */
	public function pruneCollapsedFolds():Bool {
		if (collapsedFolds.length == 0)
			return false;
		final maxLine = document.paragraphCount() - 1;
		final next:Array<TextFoldRange> = [];
		var changed = false;
		for (r in collapsedFolds) {
			if (r.startLine < 0 || r.startLine >= maxLine) {
				changed = true;
				continue;
			}
			final end = r.endLine > maxLine ? maxLine : r.endLine;
			if (end <= r.startLine) {
				changed = true;
				continue;
			}
			if (end != r.endLine)
				changed = true;
			next.push(TextFoldRange(r.startLine, end));
		}
		if (changed) {
			collapsedFolds = next;
			collapsedFoldsRevision++;
		}
		return changed;
	}

	/** Adjusts collapsed fold line bounds across edits so folds survive typing above or inside them. */
	function shiftCollapsedFoldsForEdit(oldText:String, newText:String):Void {
		final oldCps:Array<Int> = [];
		for (cp in oldText.codePoints())
			oldCps.push(cp);
		final newCps:Array<Int> = [];
		for (cp in newText.codePoints())
			newCps.push(cp);
		var prefix = 0;
		final minLen = oldCps.length < newCps.length ? oldCps.length : newCps.length;
		while (prefix < minLen && oldCps[prefix] == newCps[prefix])
			prefix++;
		var oldTail = oldCps.length;
		var newTail = newCps.length;
		while (oldTail > prefix && newTail > prefix && oldCps[oldTail - 1] == newCps[newTail - 1]) {
			oldTail--;
			newTail--;
		}
		var editStartLine = 0;
		for (i in 0...prefix)
			if (oldCps[i] == 10)
				editStartLine++;
		var removedLines = 0;
		for (i in prefix...oldTail)
			if (oldCps[i] == 10)
				removedLines++;
		var addedLines = 0;
		for (i in prefix...newTail)
			if (newCps[i] == 10)
				addedLines++;
		final editEndLine = editStartLine + removedLines;
		final lineDelta = addedLines - removedLines;
		if (lineDelta == 0 && editStartLine == editEndLine)
			return;
		final maxLine = document.paragraphCount() - 1;
		final next:Array<TextFoldRange> = [];
		var changed = false;
		for (r in collapsedFolds) {
			if (r.endLine < editStartLine) {
				next.push(r);
			} else if (r.startLine > editEndLine) {
				final ns = r.startLine + lineDelta;
				final ne = (r.endLine + lineDelta).min(maxLine);
				if (ns >= 0 && ne > ns)
					next.push(TextFoldRange(ns, ne));
				changed = true;
			} else if (r.startLine < editStartLine && editEndLine <= r.endLine) {
				final ne = (r.endLine + lineDelta).min(maxLine);
				if (ne > r.startLine)
					next.push(TextFoldRange(r.startLine, ne));
				changed = true;
			} else {
				// Edit overlapped the fold header itself: unfold cleanly.
				changed = true;
			}
		}
		if (changed) {
			collapsedFolds = next;
			collapsedFoldsRevision++;
		}
	}

	/**
	 * Incrementally shifts cached semantic tokens across any document edit so syntax colors never blink
	 * while waiting for the background LSP worker's fresh `semanticTokens/full` reply.
	 */
	function shiftSemanticTokensForEdit(oldText:String, newText:String):Void {
		final oldCps:Array<Int> = [];
		for (cp in oldText.codePoints())
			oldCps.push(cp);
		final newCps:Array<Int> = [];
		for (cp in newText.codePoints())
			newCps.push(cp);
		final oldLen = oldCps.length;
		final newLen = newCps.length;
		var prefix = 0;
		final minLen = oldLen < newLen ? oldLen : newLen;
		while (prefix < minLen && oldCps[prefix] == newCps[prefix])
			prefix++;
		var oldTail = oldLen;
		var newTail = newLen;
		while (oldTail > prefix && newTail > prefix && oldCps[oldTail - 1] == newCps[newTail - 1]) {
			oldTail--;
			newTail--;
		}
		final delta = newLen - oldLen;
		final shifted:Array<SemanticTokenSpan> = [];
		for (tok in semanticTokens) {
			if (tok.end <= prefix) {
				shifted.push(tok);
			} else if (tok.start >= oldTail) {
				final ns = tok.start + delta;
				final ne = tok.end + delta;
				if (ns >= 0 && ne > ns && ne <= newLen)
					shifted.push(SemanticTokenSpan(ns, ne, tok.tokenType));
			}
		}
		semanticTokens = shifted;
		semanticRevision = document.revision;
	}
}
