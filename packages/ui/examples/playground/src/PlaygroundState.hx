import EditorCommands;
import LspClient;
import LspModels.HoverInfo;
import LspModels.LspPositionCodec;
import LspModels.OutputLine;
import LspModels.SemanticTokenCodec;
import PlaygroundFile;
import PlaygroundFile.PanelTab;
import PlaygroundBridge;
import PlaygroundNavigation;
import PlaygroundPopups;
import PlaygroundPreview;
import PlaygroundWorkspace;
import Samples.PlaygroundSample;
import Samples.SampleFile;
import haxeon.ui.Rect;
import haxeon.ui.widgets.scroll.ScrollController;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.time.Instant;

/**
 * Top-level reactive coordinator tying together `PlaygroundWorkspace`, `PlaygroundPopups`,
 * LSP transport polling, and WebAssembly execution for the Haxeon web playground.
 */
class PlaygroundState implements Observable {
	public static inline final WORKSPACE_URI = "file:///workspace";

	static inline final PENDING_RUN_SECONDS = 0.12;
	static inline final AUTO_RUN_DEBOUNCE_SECONDS = 0.5;

	@:unobservable public final workspace:PlaygroundWorkspace;
	@:unobservable public final popups:PlaygroundPopups;
	@:unobservable public final nav:PlaygroundNavigation;
	@:unobservable public final preview:PlaygroundPreview;

	public var lightTheme:Bool = false;
	public var embedMode:Bool = false;
	public var embedTitle:String = "";
	/** One-shot run immediately after LSP ready (from `?autorun=1`). */
	public var autoRun:Bool = false;
	/** Live auto-run after clean interactive edits (debounced). */
	public var autoRunEnabled:Bool = true;
	public var outputCollapsed:Bool = false;

	public var caretRect:Null<Rect> = null;
	public var lspReady:Bool = false;
	public var lspStatus:String = "Starting Haxeon LSP…";
	public var presentationRevision:Int = 1;
	public var semanticLegend:Array<String> = [];

	// DartPad-style cursor-synced Docs panel state.
	public var cursorDocs:String = "";
	public var cursorDocsSymbol:String = "";

	// Optimized SSA IR text and compiled wasm32 artifact sizing.
	public var irText:String = "";
	public var irLoading:Bool = false;
	public var wasmBytes:Int = 0;
	public var wasmGzipBytes:Int = 0;

	// Compiler & editor options.
	public var nullSafety:String = "strict";
	public var warningsAsErrors:Bool = false;
	public var inlayHintsEnabled:Bool = true;
	public var fontSize:Float = 14.0;

	public var activeTab:PanelTab = Output;
	public var problemsCollapsed:Null<Bool> = null;
	public var splitExtent:Float = 360.0;
	public var running:Bool = false;
	/** Whether the run in flight has taken long enough for the page to say so. */
	public var runPending:Bool = false;
	public var runStatus:String = "Ready";
	public var outputLines:Array<OutputLine> = [];

	@:unobservable public final editorScroll = ScrollController();
	@:unobservable public final outputScroll = ScrollController();
	@:unobservable public final problemsScroll = ScrollController();
	@:unobservable public final completionScroll = ScrollController();
	@:unobservable public var requestFrame:() -> Void = () -> {};
	/** Asks the host to call `pollTimers` until told to stop. */
	@:unobservable public var watchRun:(Bool) -> Void = _ -> {};
	@:unobservable var pollingHost:Bool = false;
	@:unobservable var runStartedAt:Instant = Instant.now();
	@:unobservable var pendingStatus:String = "";
	@:unobservable var pendingLine:String = "";
	@:unobservable var runSeq:Int = 0;
	@:unobservable var autoRunInFlight:Bool = false;
	@:unobservable var autoRunDirty:Bool = false;
	@:unobservable var autoRunSyncReqId:Int = -1;
	@:unobservable var autoRunReadyAt:Null<Instant> = null;
	@:unobservable public var autoRunCount:Int = 0;

	@:unobservable final lsp = LspClient(PlaygroundBridge.send);
	@:unobservable var lastDocsFile:String = "";
	@:unobservable var lastDocsOffset:Int = -1;
	@:unobservable var activeDocsRequestId:Int = -1;
	@:unobservable var activeSemanticRequestId:Int = -1;
	@:unobservable var activeHighlightRequestId:Int = -1;
	@:unobservable var activeInlayHintsRequestId:Int = -1;
	@:unobservable var activeFoldingRangesRequestId:Int = -1;

	public function new(light:Bool, initialSample:PlaygroundSample, embed:Bool = false,
			runOnReady:Bool = false, title:String = "", autoRunOnEdit:Bool = true) {
		lightTheme = light;
		embedMode = embed;
		embedTitle = title;
		autoRun = runOnReady;
		autoRunEnabled = autoRunOnEdit;
		workspace = PlaygroundWorkspace(initialSample);
		popups = PlaygroundPopups();
		nav = PlaygroundNavigation();
		preview = PlaygroundPreview(lsp);
		outputLines = [
			OutputLine(System, "Click Run (or press Ctrl+Enter) to compile to WebAssembly and execute.")
		];
	}

	public function activeTabName():String {
		return switch activeTab {
			case Output: "output";
			case Docs: "docs";
			case Ir: "ir";
			case Refs: "refs";
			case Preview: "preview";
		};
	}

	public function toggleEmbedOutput():Void {
		outputCollapsed = !outputCollapsed;
		requestFrame();
	}

	public function openInFullPlayground():Void {
		sendBridge(PlaygroundBridge.openFullMessage(workspace.sampleId, workspace.encodeFilesList()));
	}

	public function problemsExpanded():Bool {
		final overrideState = problemsCollapsed;
		if (overrideState != null)
			return !overrideState;
		return workspace.totalDiagnosticCount() > 0;
	}

	public function toggleProblemsTray():Void {
		problemsCollapsed = problemsExpanded();
		requestFrame();
	}

	// --- Tab / sample / config actions ---

	/** Switches to a curated example, syncs workspace files & LSP, and resets popups. */
	public function selectSample(sample:PlaygroundSample):Void {
		replaceWorkspaceFiles(sample.id, sample.files);
		popups.toastText = null;
	}

	/** Reverts the current sample back to its curated source. */
	public function resetSample():Void {
		selectSample(Samples.byId(workspace.sampleId));
		popups.toastText = "Reset to original sample";
		requestFrame();
	}

	/** Switches the active editor file tab. */
	public function switchFile(index:Int):Void {
		if (!workspace.switchTab(index))
			return;
		dismissPopups();
		presentationRevision++;
		requestSemanticTokens();
		requestCodeLenses();
		requestFoldingRanges();
		requestCursorDocs();
		requestFrame();
	}

	/** Adds a new secondary `.hx` module tab to the workspace. */
	public function addNewFile():Void {
		final file = workspace.addFileTab();
		syncWorkspaceFilesToWorker();
		if (lspReady) {
			lsp.sendWatchedFiles([obj([field("uri", Text(file.uri())), field("type", Integer(1))])]);
			lsp.sendDidOpen(file.uri(), file.version, file.document.text);
		}
		switchFile(workspace.files.length - 1);
		popups.toastText = 'Added ${file.path}';
		requestFrame();
	}

	/** Closes a secondary `.hx` file tab or frozen stdlib tab (`Main.hx` stays open). */
	public function closeFile(index:Int):Void {
		final closing = workspace.removeFileTab(index);
		if (closing == null)
			return;
		if (lspReady && !closing.readOnly)
			lsp.sendDidClose(closing.uri());
		if (!closing.readOnly) {
			syncWorkspaceFilesToWorker();
			if (lspReady)
				lsp.sendWatchedFiles([obj([field("uri", Text(closing.uri())), field("type", Integer(3))])]);
		}
		presentationRevision++;
		requestSemanticTokens();
		if (activeTab == Docs)
			requestCursorDocs();
		requestFrame();
	}

	public function setTheme(light:Bool):Void {
		if (lightTheme == light)
			return;
		lightTheme = light;
		presentationRevision++;
		requestFrame();
	}

	public function setNullSafety(mode:String):Void {
		if (nullSafety == mode)
			return;
		nullSafety = mode;
		lspStatus = "Updating nullSafety…";
		sendBridge(PlaygroundBridge.configMessage(nullSafety, warningsAsErrors, workspace.encodeFilesList()));
		popups.toastText = 'Null safety: $mode';
		requestFrame();
	}

	public function setWarningsAsErrors(enabled:Bool):Void {
		if (warningsAsErrors == enabled)
			return;
		warningsAsErrors = enabled;
		sendBridge(PlaygroundBridge.configMessage(nullSafety, warningsAsErrors, workspace.encodeFilesList()));
		popups.toastText = enabled ? "Warnings as errors: ON" : "Warnings as errors: OFF";
		requestFrame();
	}

	public function setFontSize(nextSize:Float):Void {
		final clamped = nextSize.max(11.0).min(20.0);
		if (fontSize == clamped)
			return;
		fontSize = clamped;
		presentationRevision++;
		requestFrame();
	}

	public function setInlayHintsEnabled(enabled:Bool):Void {
		if (inlayHintsEnabled == enabled)
			return;
		inlayHintsEnabled = enabled;
		if (enabled) {
			requestInlayHints();
		} else {
			for (f in workspace.files) {
				f.inlayHints = [];
				f.inlayHintsRevision = -1;
			}
			presentationRevision++;
		}
		requestFrame();
	}

	public function setAutoRunEnabled(enabled:Bool):Void {
		if (autoRunEnabled == enabled)
			return;
		autoRunEnabled = enabled;
		if (!enabled)
			cancelAutoRunTimer();
		popups.toastText = enabled ? "Auto-run: ON" : "Auto-run: OFF";
		requestFrame();
	}

	public function toggleAutoRun():Void
		setAutoRunEnabled(!autoRunEnabled);

	public function hasWasm():Bool
		return wasmBytes > 0;

	public function wasmSizeLabel():String {
		if (wasmBytes <= 0)
			return "";
		final raw = PlaygroundBridge.formatByteSize(wasmBytes);
		if (wasmGzipBytes > 0)
			return '${PlaygroundBridge.formatByteSize(wasmGzipBytes)} gz ($raw)';
		return raw;
	}

	public function downloadWasm():Void {
		if (wasmBytes <= 0)
			return;
		sendBridge(PlaygroundBridge.downloadWasmMessage('${workspace.sampleId}.wasm'));
	}

	public function clearOutput():Void {
		outputLines = [OutputLine(System, "Output cleared.")];
		requestFrame();
	}

	public function hasCopyableOutput():Bool {
		for (line in outputLines) {
			if (line.kind == Stdout || line.kind == Stderr)
				return true;
		}
		return false;
	}

	public function copyOutput():Void {
		final lines:Array<String> = [];
		for (entry in outputLines) {
			if (entry.kind == Stdout || entry.kind == Stderr)
				lines.push(entry.text);
		}
		if (lines.length == 0) {
			popups.toastText = "No output to copy";
			requestFrame();
			return;
		}
		sendBridge(PlaygroundBridge.copyCodeMessage(lines.join("\n"), "output"));
	}

	public function copyIr():Void {
		if (irText.isEmpty())
			return;
		sendBridge(PlaygroundBridge.copyCodeMessage(irText, "IR"));
	}

	public function shareCode():Void
		sendBridge(workspace.encodeSharePayload());

	public function copyActiveCode():Void {
		sendBridge(PlaygroundBridge.copyCodeMessage(workspace.activeDocument().text, "code"));
	}

	// --- Live UI preview ---

	public function closePreview():Void {
		if (!preview.active)
			return;
		dropPreview();
		sendBridge(obj([field("type", Text("previewClose"))]));
		requestFrame();
	}

	function dropPreview():Void {
		preview.drop();
		if (activeTab == Preview)
			activeTab = Output;
	}

	// --- Popup actions ---

	public function closeCompletions():Void {
		if (popups.closeCompletions())
			requestFrame();
	}

	public function dismissPopups():Void {
		final a = popups.dismissAll();
		final b = nav.dismissAll();
		if (a || b) {
			presentationRevision++;
			requestFrame();
		}
	}

	public function closeCodeActions():Void
		popups.closeCodeActions();

	public function cancelRename():Void
		popups.cancelRename();

	public function clearCtrlHover():Void {
		if (popups.clearCtrlHover()) {
			presentationRevision++;
			requestFrame();
		}
	}

	public function setCtrlHeld(held:Bool):Void {
		if (popups.setCtrlHeld(workspace.activeDocument(), held)) {
			presentationRevision++;
			requestFrame();
		}
	}

	public function updateCtrlHover(offset:Int, isCtrl:Bool):Void {
		if (popups.updateCtrlHover(workspace.activeDocument(), offset, isCtrl)) {
			presentationRevision++;
			requestFrame();
		}
	}

	public function updateCtrlHoverHint(targetId:Int, isCtrl:Bool):Void {
		if (popups.updateCtrlHoverHint(targetId, isCtrl)) {
			presentationRevision++;
			requestFrame();
		}
	}

	// --- Editing, selection, and history ---

	/** Called when the caret moves in the active editor. */
	public function notifySelectionChanged(anchor:Int, focus:Int):Void {
		workspace.controlledSelection = null;
		workspace.selectionStart = anchor;
		workspace.selectionEnd = focus;
		if (anchor != focus) {
			popups.hover = null;
			popups.signatureHelp = null;
		}
		popups.toastText = null;
		final active = workspace.activeFile();
		active.selectionStart = anchor;
		active.selectionEnd = focus;
		if (anchor == focus && active.collapsedFolds.length > 0) {
			final caretLine = active.document.paragraphIndexAtOffset(focus.max(0).min(active.document.codepointCount));
			active.unfoldContainingLine(caretLine);
		}
		presentationRevision++;
		popups.reconcileCompletions(active.document, anchor, focus);
		if (anchor == focus && lspReady && !popups.optionsOpen) {
			if (PlaygroundPopups.isInsideCallParens(active.document, focus))
				requestSignatureHelp();
			else if (popups.signatureHelp != null)
				popups.signatureHelp = null;
			requestDocumentHighlights();
		} else if (active.highlights.length > 0) {
			active.highlights = [];
			active.highlightsRevision = -1;
		}
		if (activeTab == Docs && !popups.completionOpen)
			requestCursorDocs();
	}

	/** Called after a `TextField`-driven edit (`onEdit`). */
	public function notifyTextFieldEdit(prevAnchor:Int, prevFocus:Int, insertedText:Null<String>):Void {
		if (!workspace.recordTextFieldEdit(prevAnchor, prevFocus))
			return;
		notifyEdited(insertedText);
	}

	/** Applies an editor command (`Tab`, `Ctrl+/`, `Alt+Up`, etc.) with unified undo history. */
	public function applyCommandResult(prevAnchor:Int, prevFocus:Int,
			next:Null<EditorCommands.CommandSelection>, ?insertedText:String):Bool {
		final res = workspace.applyCommandResult(prevAnchor, prevFocus, next);
		if (!res.applied)
			return false;
		if (res.edited)
			notifyEdited(insertedText);
		else
			presentationRevision++;
		requestFrame();
		return true;
	}

	/** Unified Undo (`Ctrl+Z`). */
	public function undo():Bool {
		if (!workspace.undo())
			return false;
		dismissPopups();
		presentationRevision++;
		syncActiveDocumentChange();
		requestFrame();
		return true;
	}

	/** Unified Redo (`Ctrl+Y` / `Ctrl+Shift+Z`). */
	public function redo():Bool {
		if (!workspace.redo())
			return false;
		dismissPopups();
		presentationRevision++;
		syncActiveDocumentChange();
		requestFrame();
		return true;
	}

	/** Called after any document mutation (typing, paste, formatting). */
	public function notifyEdited(insertedText:Null<String>):Void {
		final active = workspace.activeFile();
		if (active.readOnly)
			return;
		popups.hover = null;
		popups.toastText = null;
		active.selectionStart = workspace.selectionStart;
		active.selectionEnd = workspace.selectionEnd;
		presentationRevision++;
		final triggerDot = insertedText != null && insertedText.endsWith(".");
		final continueCmp = popups.completionOpen && insertedText != null && insertedText.byteLength() == 1
			&& PlaygroundPopups.isWordChar(insertedText);
		final deletingInCmp = popups.completionOpen && (insertedText == null || insertedText.isEmpty());
		final wantsCompletion = triggerDot || continueCmp;
		syncActiveDocumentChange(!wantsCompletion);
		if (triggerDot) {
			requestCompletion();
			requestSemanticTokens();
		} else if (continueCmp) {
			if (popups.hasLoadedCompletions())
				popups.reconcileCompletions(active.document, workspace.selectionStart, workspace.selectionEnd);
			else
				requestCompletion();
			requestSemanticTokens();
		} else if (deletingInCmp) {
			popups.reconcileCompletions(active.document, workspace.selectionStart, workspace.selectionEnd);
		} else if (insertedText == "(" || insertedText == "," || insertedText == ":"
			|| PlaygroundPopups.isInsideCallParens(active.document, workspace.selectionEnd)) {
			if (popups.completionOpen)
				closeCompletions();
			requestSignatureHelp();
		} else if (insertedText == ")") {
			if (popups.completionOpen)
				closeCompletions();
			popups.signatureHelp = null;
		} else {
			if (popups.signatureHelp != null)
				popups.signatureHelp = null;
			if (popups.completionOpen)
				closeCompletions();
		}
		if (activeTab == Docs && !wantsCompletion)
			requestCursorDocs();
	}

	// --- LSP request dispatch ---

	public function requestSemanticTokens():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		activeSemanticRequestId = lsp.requestSemanticTokens(file.uri(), file.path);
	}

	public function requestCompletion():Void {
		final file = workspace.activeFile();
		final doc = file.document;
		final caret = workspace.selectionEnd.max(0).min(doc.codepointCount);
		popups.beginCompletion(doc, caret);
		if (!lspReady) {
			popups.pendingCompletionAfterReady = true;
			requestFrame();
			return;
		}
		popups.pendingCompletionAfterReady = false;
		popups.activeCompletionRequestId = lsp.requestTextPosition("textDocument/completion", file.uri(), doc, caret,
			file.path);
		requestFrame();
	}

	public function requestHoverAt(offset:Int, x:Float, y:Float):Void {
		if (!lspReady || popups.completionOpen || popups.optionsOpen || popups.pointerDown
			|| workspace.selectionStart != workspace.selectionEnd) {
			popups.hover = null;
			return;
		}
		final file = workspace.activeFile();
		final doc = file.document;
		if (offset < 0 || offset >= doc.codepointCount) {
			popups.hover = null;
			return;
		}
		if (popups.pendingHoverOffset == offset && popups.hover != null)
			return;
		popups.pendingHoverOffset = offset;
		popups.pendingHoverX = x;
		popups.pendingHoverY = y;
		popups.activeHoverRequestId = lsp.requestTextPosition("textDocument/hover", file.uri(), doc, offset, file.path);
	}

	/** DartPad-style live cursor docs lookup via LSP hover. */
	public function requestCursorDocs():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		final doc = file.document;
		final caret = workspace.selectionEnd.max(0).min(doc.codepointCount);
		if (lastDocsFile == file.path && lastDocsOffset == caret)
			return;
		lastDocsFile = file.path;
		lastDocsOffset = caret;
		cursorDocsSymbol = PlaygroundPopups.extractWordAround(doc, caret);
		activeDocsRequestId = lsp.requestTextPosition("textDocument/hover", file.uri(), doc, caret, file.path);
	}

	public function requestSignatureHelp():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		popups.activeSignatureRequestId = lsp.requestTextPosition("textDocument/signatureHelp", file.uri(),
			file.document, workspace.selectionEnd, file.path);
	}

	public function requestFormatting():Void {
		if (!lspReady || workspace.activeFile().readOnly)
			return;
		final file = workspace.activeFile();
		lsp.requestFormatting(file.uri(), file.path);
	}

	public function requestDefinition():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		lsp.requestTextPosition("textDocument/definition", file.uri(), file.document, workspace.selectionEnd,
			file.path);
	}

	public function requestDocumentHighlights():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		final doc = file.document;
		final caret = workspace.selectionEnd.max(0).min(doc.codepointCount);
		final word = PlaygroundPopups.extractWordAround(doc, caret);
		if (word.isEmpty() || PlaygroundPopups.isKeyword(word)) {
			if (file.highlights.length > 0) {
				file.highlights = [];
				file.highlightsRevision = -1;
				presentationRevision++;
			}
			return;
		}
		activeHighlightRequestId = lsp.requestTextPosition("textDocument/documentHighlight", file.uri(), doc, caret,
			file.path);
	}

	public function requestCodeActions(?startOffset:Int, ?endOffset:Int):Void {
		if (!lspReady || workspace.activeFile().readOnly)
			return;
		final file = workspace.activeFile();
		final doc = file.document;
		var s = startOffset ?? workspace.selectionStart.min(workspace.selectionEnd);
		var e = endOffset ?? workspace.selectionStart.max(workspace.selectionEnd);
		if (startOffset == null && s == e) {
			final curLine = doc.paragraphIndexAtOffset(s.max(0).min(doc.codepointCount));
			final para = doc.paragraphRangeAtIndex(curLine);
			var foundStart = -1;
			var foundEnd = -1;
			for (d in file.diagnostics) {
				if (d.line == curLine) {
					if (foundStart < 0 || d.start < foundStart)
						foundStart = d.start;
					if (d.end > foundEnd)
						foundEnd = d.end;
				}
			}
			if (foundStart >= 0) {
				s = foundStart;
				e = foundEnd;
			} else {
				s = para.start;
				e = para.end;
			}
		}
		closeCompletions();
		popups.hover = null;
		popups.activeCodeActionRequestId = lsp.requestCodeActions(file.uri(), doc, s, e, file.path);
	}

	public function requestQuickFixForProblem(fileIndex:Int, startOffset:Int, endOffset:Int):Void {
		if (fileIndex >= 0 && fileIndex < workspace.files.length && fileIndex != workspace.activeFileIndex)
			switchFile(fileIndex);
		jumpToOffset(startOffset);
		requestCodeActions(startOffset, endOffset);
	}

	public function acceptCodeAction(index:Int):Void {
		if (!popups.codeActionsOpen || index < 0 || index >= popups.codeActions.length)
			return;
		final action = popups.codeActions[index];
		popups.closeCodeActions();
		final count = applyWorkspaceEdits(action.edits);
		if (count > 0)
			popups.toastText = 'Applied: ${action.title}';
		requestFrame();
	}

	public function requestPrepareRename():Void {
		if (!lspReady || workspace.activeFile().readOnly)
			return;
		final file = workspace.activeFile();
		final caret = workspace.selectionEnd.max(0).min(file.document.codepointCount);
		popups.beginRename(file.path, caret);
		popups.activePrepareRenameRequestId = lsp.requestTextPosition("textDocument/prepareRename", file.uri(),
			file.document, caret, file.path);
	}

	public function commitRename():Void {
		if (!popups.renameOpen || !lspReady)
			return;
		final nextName = popups.renameDraft.trim();
		final orig = popups.renameSymbol;
		if (nextName.isEmpty() || nextName == orig) {
			popups.cancelRename();
			return;
		}
		final file = workspace.findFileByPath(popups.renameTargetFile) ?? workspace.activeFile();
		final offset = popups.renameTargetOffset;
		popups.cancelRename();
		popups.activeRenameRequestId = lsp.requestRename(file.uri(), file.document, offset, nextName, file.path);
		requestFrame();
	}

	public function requestInlayHints():Void {
		if (!lspReady || !inlayHintsEnabled)
			return;
		final file = workspace.activeFile();
		activeInlayHintsRequestId = lsp.requestInlayHints(file.uri(), file.document, file.path);
	}

	public function requestDocumentSymbols():Void {
		if (!lspReady) {
			popups.toastText = "LSP is still starting…";
			requestFrame();
			return;
		}
		popups.dismissAll();
		nav.beginOutline();
		final file = workspace.activeFile();
		nav.activeSymbolsRequestId = lsp.requestDocumentSymbols(file.uri(), file.path);
		requestFrame();
	}

	public function acceptOutlineSymbol(index:Int):Void {
		if (!nav.outlineOpen || index < 0 || index >= nav.outlineItems.length)
			return;
		final sym = nav.outlineItems[index];
		nav.closeOutline();
		final active = workspace.activeFile();
		active.unfoldContainingLine(active.document
			.paragraphIndexAtOffset(sym.start.max(0).min(active.document.codepointCount)));
		workspace.setSelection(sym.start, sym.end > sym.start ? sym.end : sym.start, true);
		presentationRevision++;
		requestCursorDocs();
		requestFrame();
	}

	public function requestReferences():Void {
		if (!lspReady) {
			popups.toastText = "LSP is still starting…";
			requestFrame();
			return;
		}
		final file = workspace.activeFile();
		final doc = file.document;
		final caret = workspace.selectionEnd.max(0).min(doc.codepointCount);
		final sym = PlaygroundPopups.extractWordAround(doc, caret);
		nav.beginReferences(!sym.isEmpty() ? sym : "symbol");
		activeTab = Refs;
		if (embedMode)
			outputCollapsed = false;
		nav.activeReferencesRequestId = lsp.requestReferences(file.uri(), doc, caret, file.path);
		requestFrame();
	}

	public function jumpToReference(index:Int):Void {
		if (index < 0 || index >= nav.references.length)
			return;
		final ref = nav.references[index];
		if (ref.fileIndex >= 0 && ref.fileIndex < workspace.files.length) {
			if (ref.fileIndex != workspace.activeFileIndex)
				switchFile(ref.fileIndex);
			final active = workspace.activeFile();
			final doc = active.document;
			final s = ref.start.max(0).min(doc.codepointCount);
			final e = ref.end.max(s).min(doc.codepointCount);
			active.unfoldContainingLine(doc.paragraphIndexAtOffset(s));
			workspace.setSelection(s, e, true);
			dismissPopups();
			requestCursorDocs();
			requestFrame();
			return;
		}
		navigateToLocation(ref.uri, ref.line, ref.column);
	}

	public function requestCodeLenses():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		nav.activeCodeLensRequestId = lsp.requestCodeLenses(file.uri(), file.path);
	}

	public function requestFoldingRanges():Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		activeFoldingRangesRequestId = lsp.requestFoldingRanges(file.uri(), file.path);
	}

	/** Toggles a folding range from the gutter chevron. */
	public function toggleFold(range:LspModels.LspFoldingRange):Void {
		final file = workspace.activeFile();
		if (!file.toggleFold(range))
			return;
		final doc = file.document;
		final caretLine = doc.paragraphIndexAtOffset(workspace.selectionEnd.max(0).min(doc.codepointCount));
		if (file.isFoldCollapsed(range.startLine) && caretLine > range.startLine && caretLine <= range.endLine) {
			final headerEnd = doc.paragraphRangeAtIndex(range.startLine).end;
			workspace.setSelection(headerEnd, headerEnd, true);
		}
		presentationRevision++;
		requestFrame();
	}

	/** Unfolds a collapsed range (e.g. from clicking its inline `…` pill or auto-unfold). */
	public function unfoldRange(range:haxeon.ui.widgets.text.TextDecoration.TextFoldRange):Void {
		if (!workspace.activeFile().unfoldRange(range))
			return;
		presentationRevision++;
		requestFrame();
	}

	/** Folds the innermost uncollapsed folding range containing the cursor (`Ctrl+Shift+[`). */
	public function foldAtCursor():Bool {
		final file = workspace.activeFile();
		final doc = file.document;
		final line = doc.paragraphIndexAtOffset(workspace.selectionEnd.max(0).min(doc.codepointCount));
		var best:Null<LspModels.LspFoldingRange> = null;
		var bestSpan = 0;
		for (r in file.foldingRanges) {
			if (line < r.startLine || line > r.endLine || file.isFoldCollapsed(r.startLine))
				continue;
			final span = r.endLine - r.startLine;
			if (best == null || span < bestSpan) {
				best = r;
				bestSpan = span;
			}
		}
		if (best == null)
			return false;
		toggleFold(best);
		return true;
	}

	/** Unfolds the collapsed folding range at or enclosing the cursor (`Ctrl+Shift+]`). */
	public function unfoldAtCursor():Bool {
		final file = workspace.activeFile();
		final doc = file.document;
		final line = doc.paragraphIndexAtOffset(workspace.selectionEnd.max(0).min(doc.codepointCount));
		var target:Null<haxeon.ui.widgets.text.TextDecoration.TextFoldRange> = null;
		for (r in file.collapsedFolds) {
			if (r.startLine == line || (r.startLine < line && line <= r.endLine)) {
				target = r;
				break;
			}
		}
		if (target == null)
			return false;
		unfoldRange(target);
		return true;
	}

	/** Number of collapsed folds in the active file (exposed in `Main.snapshot()`). */
	public function collapsedFoldCount():Int
		return workspace.activeFile().collapsedFolds.length;

	public function runCodeLens(index:Int):Void {
		final lenses = workspace.activeFile().codeLenses;
		if (running || index < 0 || index >= lenses.length)
			return;
		final lens = lenses[index];
		workspace.setSelection(lens.start, lens.start, true);
		runTestLenses([lens], lens.displayName);
	}

	public function runAllCodeLenses():Void {
		final lenses = workspace.activeFile().codeLenses;
		if (running || lenses.length == 0)
			return;
		runTestLenses(lenses, '${lenses.length} tests');
	}

	function runTestLenses(lenses:Array<PlaygroundNavigation.LspCodeLensItem>, label:String):Void {
		cancelAutoRunTimer();
		autoRunDirty = false;
		final seq = ++runSeq;
		beginRun('Running test: $label…', 'Compiling test runner ($label) -> wasm32…', false);
		final runnerCode = PlaygroundNavigation.buildTestRunnerSource(lenses);
		final payloadFiles:Array<JsonValue> = [];
		for (f in workspace.files) {
			if (f.readOnly)
				continue;
			payloadFiles.push(obj([
				field("path", Text(f.path)),
				field("text", Text(f.document.text))
			]));
		}
		payloadFiles.push(obj([
			field("path", Text("__PlaygroundTestRunner__.hx")),
			field("text", Text(runnerCode))
		]));
		sendBridge(PlaygroundBridge.compileMessage("run", "__PlaygroundTestRunner__", nullSafety, warningsAsErrors,
			List(payloadFiles), false, seq));
		requestFrame();
	}

	public function acceptCompletion(index:Int):Void {
		if (!popups.completionOpen || index < 0 || index >= popups.completionItems.length)
			return;
		final item = popups.completionItems[index];
		final active = workspace.activeFile();
		if (active.readOnly)
			return;
		final doc = active.document;
		final docLen = doc.codepointCount;
		active.recordUndoBeforeEdit(workspace.selectionStart, workspace.selectionEnd);

		final mainStart = popups.completionPrefixStart.max(0).min(docLen);
		final wordEnd = PlaygroundPopups.findWordEnd(doc, mainStart);
		final mainEnd = workspace.selectionEnd.max(wordEnd).min(docLen);
		final insert = PlaygroundPopups.stripSnippetPlaceholders(item.insertText);

		final edits:Array<{start:Int, end:Int, newText:String, isMain:Bool}> = [
			{start: mainStart, end: mainEnd, newText: insert, isMain: true}
		];
		var nextPos = mainStart + insert.codePointCount();
		var appliedAdditional = 0;
		for (extra in item.additionalTextEdits) {
			final es = extra.start.max(0).min(docLen);
			final ee = extra.end.max(es).min(docLen);
			// Skip edits that overlap the main replacement span to avoid corrupting the buffer.
			if ((es < mainStart && ee > mainStart) || (es > mainStart && es < mainEnd))
				continue;
			edits.push({start: es, end: ee, newText: extra.newText, isMain: false});
			appliedAdditional++;
			if (ee <= mainStart)
				nextPos += extra.newText.codePointCount() - (ee - es);
		}

		// Apply in reverse-offset order so earlier offsets remain valid; tie-break puts main before imports at same offset.
		edits.sort((a, b) -> {
			if (a.start != b.start)
				return b.start - a.start;
			if (a.end != b.end)
				return b.end - a.end;
			return (b.isMain ? 1 : 0) - (a.isMain ? 1 : 0);
		});
		for (e in edits)
			doc.replace(e.start, e.end, e.newText);

		active.commitCurrentText();
		nextPos = nextPos.max(0).min(doc.codepointCount);
		workspace.setSelection(nextPos, nextPos, true);
		popups.closeCompletions();
		if (appliedAdditional > 0 && !item.importHint.isEmpty())
			popups.toastText = 'Auto-imported ${item.importHint}';
		presentationRevision++;
		syncActiveDocumentChange();
		if (activeTab == Docs)
			requestCursorDocs();
		requestFrame();
	}

	public function jumpToProblem(fileIndex:Int, offset:Int):Void {
		if (fileIndex >= 0 && fileIndex < workspace.files.length && fileIndex != workspace.activeFileIndex)
			switchFile(fileIndex);
		jumpToOffset(offset);
	}

	public function jumpToOffset(offset:Int):Void {
		final active = workspace.activeFile();
		active.unfoldContainingLine(active.document
			.paragraphIndexAtOffset(offset.max(0).min(active.document.codepointCount)));
		workspace.setSelection(offset, offset, true);
		dismissPopups();
		requestCursorDocs();
		requestFrame();
	}

	// --- Execution & bridge transport ---

	/** Asks the Web Worker to compile the current workspace to `wasm32` and run it. */
	public function triggerRun():Void {
		if (running && !autoRunInFlight)
			return;
		cancelAutoRunTimer();
		autoRunDirty = false;
		final seq = ++runSeq;
		beginRun("Compiling to WebAssembly…", "Compiling workspace -> wasm32…", false);
		sendBridge(PlaygroundBridge.compileMessage("run", "Main", nullSafety, warningsAsErrors,
			workspace.encodeFilesList(), false, seq));
		requestFrame();
	}

	function triggerAutoRun():Void {
		if (!autoRunEnabled || !lspReady || hasCompileBlockingDiagnostics())
			return;
		if (running && !autoRunInFlight)
			return;
		cancelAutoRunTimer();
		autoRunDirty = false;
		autoRunCount++;
		final seq = ++runSeq;
		beginRun("Auto-running…", "Compiling workspace -> wasm32…", true);
		sendBridge(PlaygroundBridge.compileMessage("run", "Main", nullSafety, warningsAsErrors,
			workspace.encodeFilesList(), true, seq));
		requestFrame();
	}

	/**
		Marks a run in flight. The last run's status and output stay until `checkPendingRun` finds it slow, so a warm run
		replaces them in one frame.
	 **/
	function beginRun(status:String, line:String, isAuto:Bool):Void {
		running = true;
		autoRunInFlight = isAuto;
		runPending = false;
		runStartedAt = Instant.now();
		pendingStatus = status;
		pendingLine = line;
		if (!isAuto) {
			popups.toastText = null;
			// A re-run keeps the preview on screen until the result says where to look.
			if (activeTab != Preview)
				activeTab = Output;
			if (embedMode)
				outputCollapsed = false;
		}
		updateHostPoll();
	}

	public function pollTimers():Void {
		checkPendingRun();
		checkAutoRunTimer();
		updateHostPoll();
	}

	public function checkPendingRun():Void {
		if (!running || runPending)
			return;
		if (runStartedAt.elapsed() < PENDING_RUN_SECONDS)
			return;
		runPending = true;
		runStatus = pendingStatus;
		if (!autoRunInFlight)
			outputLines = [OutputLine(System, pendingLine)];
		requestFrame();
	}

	function checkAutoRunTimer():Void {
		final readyAt = autoRunReadyAt;
		if (readyAt == null)
			return;
		if (!autoRunEnabled || !autoRunDirty || !lspReady || hasCompileBlockingDiagnostics()) {
			autoRunReadyAt = null;
			return;
		}
		if (readyAt.elapsed() < AUTO_RUN_DEBOUNCE_SECONDS)
			return;
		triggerAutoRun();
	}

	function updateHostPoll():Void {
		final needsPoll = (running && !runPending) || (autoRunEnabled && autoRunReadyAt != null);
		if (needsPoll == pollingHost)
			return;
		pollingHost = needsPoll;
		watchRun(needsPoll);
	}

	function cancelAutoRunTimer():Void {
		autoRunReadyAt = null;
		autoRunSyncReqId = -1;
		updateHostPoll();
	}

	function hasCompileBlockingDiagnostics():Bool {
		if (workspace.errorCount() > 0)
			return true;
		if (warningsAsErrors && workspace.warningCount() > 0)
			return true;
		return false;
	}

	function markEditedForAutoRun():Void {
		if (!lspReady)
			return;
		autoRunDirty = true;
		autoRunReadyAt = null;
		autoRunSyncReqId = activeFoldingRangesRequestId;
		updateHostPoll();
	}

	function onDiagnosticsSettled(?settledReqId:Int):Void {
		if (!autoRunDirty || !autoRunEnabled || !lspReady)
			return;
		if (settledReqId != null) {
			if (autoRunSyncReqId < 0 || settledReqId != autoRunSyncReqId)
				return;
			autoRunSyncReqId = -1;
		} else if (autoRunSyncReqId >= 0) {
			// A fresh publishDiagnostics arrived while waiting on the latest edit's sync point.
			if (hasCompileBlockingDiagnostics()) {
				autoRunReadyAt = null;
				updateHostPoll();
				return;
			}
		}
		if (hasCompileBlockingDiagnostics()) {
			autoRunReadyAt = null;
			updateHostPoll();
			return;
		}
		if (autoRunReadyAt == null)
			autoRunReadyAt = Instant.now();
		updateHostPoll();
	}

	function endRun():Void {
		running = false;
		autoRunInFlight = false;
		runPending = false;
		updateHostPoll();
	}

	/** Compiles on demand to populate the IR tab when the user opens it before clicking Run. */
	public function requestIrIfNeeded():Void {
		if (!irText.isEmpty() || irLoading || running)
			return;
		irLoading = true;
		sendBridge(PlaygroundBridge.compileMessage("warm", "Main", nullSafety, warningsAsErrors,
			workspace.encodeFilesList()));
		requestFrame();
	}

	/** Handles one JSON message delivered from the JS host / Web Worker. */
	public function handleBridgeMessage(raw:String):Void {
		final parsed = PlaygroundBridge.parse(raw);
		if (parsed == null)
			return;
		final kind = parsed.string("type") ?? "";
		switch kind {
			case "workerReady":
				lspStatus = "Initializing LSP…";
				syncWorkspaceFilesToWorker();
				lsp.sendInitialize(WORKSPACE_URI);
			case "compilerReady":
				if (!autoRun)
					requestIrIfNeeded();
			case "workerReinitialized":
				lspReady = false;
				lspStatus = "Re-indexing LSP…";
				lsp.sendInitialize(WORKSPACE_URI);
			case "workerError":
				lspStatus = "LSP unavailable";
				// The error below must outlive the pending state.
				endRun();
				outputLines = [OutputLine(Stderr, parsed.string("message") ?? "Unknown worker error")];
			case "lsp":
				final payload = parsed.object("message");
				if (payload != null)
					handleLspMessage(payload);
			case "stdlibFile":
				openStdlibFile(parsed);
			case "warmResult":
				irLoading = false;
				final ir = parsed.string("ir") ?? "";
				if (!ir.isEmpty())
					irText = ir;
				final wb = parsed.int("wasmBytes") ?? 0;
				if (wb > 0) {
					wasmBytes = wb;
					wasmGzipBytes = parsed.int("wasmGzipBytes") ?? 0;
				}
			case "runCancelled":
				endRun();
			case "runResult":
				handleRunResult(parsed);
			case "loadShared":
				final shared = PlaygroundWorkspace.decodeSharedPayload(parsed);
				if (shared != null) {
					replaceWorkspaceFiles(shared.sampleId, shared.files);
					popups.toastText = "Loaded shared snippet from URL";
				}
			case "configure":
				final nextEmbed = parsed.bool("embed");
				if (nextEmbed != null)
					embedMode = nextEmbed;
				final nextTitle = parsed.string("title");
				if (nextTitle != null)
					embedTitle = nextTitle;
				final nextAutoRun = parsed.bool("autorun");
				if (nextAutoRun != null)
					autoRun = nextAutoRun;
				final nextAutoRunEnabled = parsed.bool("autoRunEnabled");
				if (nextAutoRunEnabled != null) {
					autoRunEnabled = nextAutoRunEnabled;
					if (!autoRunEnabled)
						cancelAutoRunTimer();
				}
				final shared = PlaygroundWorkspace.decodeSharedPayload(parsed);
				if (shared != null) {
					replaceWorkspaceFiles(shared.sampleId, shared.files);
				} else {
					final nextSample = parsed.string("sample");
					if (nextSample != null && !nextSample.isEmpty() && nextSample != workspace.sampleId)
						replaceWorkspaceFiles(nextSample, Samples.byId(nextSample).files);
				}
				if (autoRun && lspReady && !running) {
					autoRun = false;
					triggerRun();
				}
			case "previewStatus":
				preview.status = parsed.string("text") ?? "";
			case "previewMode":
				preview.setMode(this, parsed.bool("canvas") ?? false);
			case "previewFrame":
				preview.showFrame(parsed.int("slot") ?? 0, parsed.int("width") ?? 0, parsed.int("height") ?? 0);
			case "previewCursor":
				preview.setCursor(parsed.string("cursor") ?? "");
			case "toast":
				popups.toastText = parsed.string("text");
			case "theme":
				setTheme(parsed.string("theme") == "light");
			case _:
		}
		requestFrame();
	}

	function replaceWorkspaceFiles(nextSampleId:String, nextSampleFiles:Array<SampleFile>):Void {
		dismissPopups();
		closePreview();
		cancelAutoRunTimer();
		autoRunDirty = false;
		final diff = workspace.replaceFiles(nextSampleId, nextSampleFiles);
		lastDocsFile = "";
		lastDocsOffset = -1;
		cursorDocs = "";
		cursorDocsSymbol = "";
		irText = "";
		wasmBytes = 0;
		wasmGzipBytes = 0;
		presentationRevision++;
		syncWorkspaceFilesToWorker();
		if (lspReady) {
			final watchedChanges:Array<JsonValue> = [];
			for (old in diff.closed) {
				lsp.sendDidClose(old.uri());
				watchedChanges.push(obj([field("uri", Text(old.uri())), field("type", Integer(3))]));
			}
			for (f in diff.added)
				watchedChanges.push(obj([field("uri", Text(f.uri())), field("type", Integer(1))]));
			if (watchedChanges.length > 0)
				lsp.sendWatchedFiles(watchedChanges);
			// Open newly added sibling modules BEFORE updating Main.hx so cross-module imports resolve immediately.
			for (f in diff.added)
				lsp.sendDidOpen(f.uri(), f.version, f.document.text);
			for (f in diff.updated)
				lsp.sendDidChange(f.uri(), f.version, f.document.text);
			requestSemanticTokens();
			requestCodeLenses();
			requestFoldingRanges();
			requestCursorDocs();
		}
		requestFrame();
	}

	function applyWorkspaceEdits(edits:Array<LspModels.LspWorkspaceTextEdit>):Int {
		final count = workspace.applyWorkspaceEdits(edits, target -> {
			lsp.sendDidChange(target.uri(), target.version, target.document.text);
		});
		if (count > 0) {
			presentationRevision++;
			requestSemanticTokens();
			if (inlayHintsEnabled)
				requestInlayHints();
			requestDocumentHighlights();
			requestFoldingRanges();
			markEditedForAutoRun();
		}
		return count;
	}

	function syncWorkspaceFilesToWorker():Void {
		sendBridge(PlaygroundBridge.syncFilesMessage(workspace.encodeFilesList()));
	}

	function syncActiveDocumentChange(includeSemanticTokens:Bool = true):Void {
		if (!lspReady)
			return;
		final file = workspace.activeFile();
		file.version++;
		lsp.sendDidChange(file.uri(), file.version, file.document.text);
		if (includeSemanticTokens)
			requestSemanticTokens();
		if (inlayHintsEnabled)
			requestInlayHints();
		requestCodeLenses();
		requestFoldingRanges();
		markEditedForAutoRun();
	}

	function handleLspMessage(msg:JsonObject):Void {
		final method = msg.string("method");
		if (method != null) {
			if (method == "textDocument/publishDiagnostics") {
				final params = msg.object("params");
				if (params != null)
					applyDiagnostics(params);
			}
			return;
		}
		final reply = lsp.matchReply(msg);
		if (reply == null)
			return;
		final id = reply.id;
		final reqMethod = reply.method;
		final reqFile = reply.filePath;
		final result = reply.result;
		if (result == null) {
			if (reqMethod == "textDocument/definition")
				handleMissingDefinition();
			else if (reqMethod == "textDocument/hover" && id == activeDocsRequestId)
				cursorDocs = builtinDocsFor(cursorDocsSymbol);
			else if (reqMethod == "textDocument/prepareRename" && id == popups.activePrepareRenameRequestId)
				popups.toastText = "Symbol at cursor cannot be renamed";
			else if (reqMethod == "textDocument/codeAction" && id == popups.activeCodeActionRequestId)
				popups.toastText = "No code actions at cursor";
			else if (reqMethod == "textDocument/documentSymbol" && id == nav.activeSymbolsRequestId)
				nav.applyOutline([]);
			else if (reqMethod == "textDocument/references" && id == nav.activeReferencesRequestId)
				nav.applyReferences([]);
			else if (reqMethod == "textDocument/codeLens" && id == nav.activeCodeLensRequestId) {
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target != null) {
					target.codeLenses = [];
					target.codeLensesRevision = target.document.revision;
				}
			} else if (reqMethod == "textDocument/foldingRange" && id == activeFoldingRangesRequestId) {
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target != null) {
					target.foldingRanges = [];
					target.foldingRangesRevision = target.document.revision;
					presentationRevision++;
				}
				onDiagnosticsSettled(id);
			}
			return;
		}

		switch reqMethod {
			case "initialize":
				final caps = result.asObject()?.object("capabilities");
				final legend = caps?.object("semanticTokensProvider")?.object("legend")?.array("tokenTypes");
				if (legend != null) {
					semanticLegend = [];
					for (entry in legend) {
						final name = entry.asText();
						if (name != null)
							semanticLegend.push(name);
					}
				}
				lspReady = true;
				lspStatus = "LSP ready";
				lsp.sendNotification("initialized", obj([]));
				for (f in workspace.files)
					lsp.sendDidOpen(f.uri(), f.version, f.document.text);
				if (popups.pendingCompletionAfterReady)
					requestCompletion();
				requestSemanticTokens();
				requestCodeLenses();
				requestFoldingRanges();
				if (inlayHintsEnabled)
					requestInlayHints();
				if (activeTab == Docs)
					requestCursorDocs();
				if (autoRun) {
					autoRun = false;
					triggerRun();
				}
			case "textDocument/semanticTokens/full":
				if (id != activeSemanticRequestId)
					return;
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target == null)
					return;
				final data = result.asObject()?.array("data");
				if (data != null) {
					target.semanticTokens = SemanticTokenCodec.decode(target.document, data, semanticLegend);
					target.semanticRevision = target.document.revision;
					presentationRevision++;
				}
			case "textDocument/hover":
				final contents = result.asObject()?.field("contents");
				final text = SemanticTokenCodec.extractMarkup(contents).trim();
				if (id == popups.activeHoverRequestId) {
					if (!text.isEmpty() && !popups.pointerDown
						&& workspace.selectionStart == workspace.selectionEnd
						&& !popups.completionOpen && !popups.optionsOpen) {
						popups.hover = HoverInfo(popups.pendingHoverOffset, text,
							popups.pendingHoverX, popups.pendingHoverY);
					}
					else {
						popups.hover = null;
					}
				} else if (id == activeDocsRequestId) {
					cursorDocs = !text.isEmpty() ? text : builtinDocsFor(cursorDocsSymbol);
				}
			case "textDocument/completion":
				if (id != popups.activeCompletionRequestId)
					return;
				popups.applyCompletions(workspace.activeDocument(),
					workspace.selectionStart, workspace.selectionEnd, result);
			case "completionItem/resolve":
				if (id != popups.activeCompletionResolveRequestId)
					return;
				popups.applyCompletionResolve(workspace.activeDocument(), result);
			case "textDocument/signatureHelp":
				if (id != popups.activeSignatureRequestId)
					return;
				popups.signatureHelp = LspClient.decodeSignatureHelp(result);
			case "textDocument/formatting":
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target != null && workspace.applyFormattingEdits(target, result)
					&& target == workspace.activeFile()) {
					presentationRevision++;
					syncActiveDocumentChange();
					popups.toastText = 'Formatted ${target.path}';
				}
			case "textDocument/definition":
				applyDefinition(result);
			case "textDocument/documentHighlight":
				if (id != activeHighlightRequestId)
					return;
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target == null)
					return;
				target.highlights = LspClient.decodeDocumentHighlights(target.document, result);
				target.highlightsRevision = target.document.revision;
				presentationRevision++;
			case "textDocument/codeAction":
				if (id != popups.activeCodeActionRequestId)
					return;
				final parsed = LspClient.decodeCodeActions(uri -> workspace.findFileByUri(uri)?.document, result);
				if (parsed.length == 0) {
					popups.closeCodeActions();
					popups.toastText = "No code actions available here";
				} else {
					popups.showCodeActions(parsed);
				}
			case "textDocument/prepareRename":
				if (id != popups.activePrepareRenameRequestId)
					return;
				final resObj = result.asObject();
				final target = workspace.findFileByPath(popups.renameTargetFile) ?? workspace.activeFile();
				var sym = resObj?.string("placeholder") ?? "";
				if (sym.isEmpty()) {
					final rangeObj = resObj?.object("range") ?? resObj;
					final decoded = SemanticTokenCodec.decodeRange(target.document, rangeObj);
					if (decoded != null && decoded.end > decoded.start)
						sym = target.document.sliceCodepoints(decoded.start, decoded.end);
				}
				if (sym.isEmpty())
					popups.toastText = "Symbol at cursor cannot be renamed";
				else
					popups.openRename(sym);
			case "textDocument/rename":
				if (id != popups.activeRenameRequestId)
					return;
				final edits = LspClient.decodeWorkspaceEdit(uri -> workspace.findFileByUri(uri)?.document,
					result.asObject());
				final applied = applyWorkspaceEdits(edits);
				popups.toastText = applied > 0
					? 'Renamed symbol ($applied ${applied == 1 ? "edit" : "edits"})'
					: "Rename produced no edits (name may collide)";
			case "textDocument/inlayHint":
				if (id != activeInlayHintsRequestId)
					return;
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target == null)
					return;
				target.inlayHints = LspClient.decodeInlayHints(target.document, result);
				target.inlayHintsRevision = target.document.revision;
				presentationRevision++;
			case "textDocument/documentSymbol":
				if (id != nav.activeSymbolsRequestId)
					return;
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target == null)
					return;
				nav.applyOutline(PlaygroundNavigation.decodeDocumentSymbols(target.document, result));
			case "textDocument/references":
				if (id != nav.activeReferencesRequestId)
					return;
				nav.applyReferences(PlaygroundNavigation.decodeReferences(workspace.files, result));
			case "textDocument/codeLens":
				if (id != nav.activeCodeLensRequestId)
					return;
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target == null)
					return;
				target.codeLenses = PlaygroundNavigation.decodeCodeLenses(target.document, target.path, result);
				target.codeLensesRevision = target.document.revision;
			case "textDocument/foldingRange":
				if (id != activeFoldingRangesRequestId)
					return;
				final target = reqFile != null ? workspace.findFileByPath(reqFile) : workspace.activeFile();
				if (target == null)
					return;
				target.foldingRanges = LspClient.decodeFoldingRanges(result);
				target.foldingRangesRevision = target.document.revision;
				target.pruneCollapsedFolds();
				presentationRevision++;
				onDiagnosticsSettled(id);
			case _:
		}
	}

	function applyDiagnostics(params:JsonObject):Void {
		final uri = params.string("uri") ?? "";
		final target = workspace.findFileByUri(uri);
		if (target == null)
			return;
		final hadProblems = workspace.totalDiagnosticCount() > 0;
		target.diagnostics = LspClient.decodeDiagnostics(target.document, params.array("diagnostics"));
		final hasProblems = workspace.totalDiagnosticCount() > 0;
		if (hadProblems != hasProblems)
			problemsCollapsed = null;
		workspace.diagnosticsRevision++;
		presentationRevision++;
		onDiagnosticsSettled();
	}

	public function navigateToInlayHint(hintIndex:Int):Bool {
		final file = workspace.activeFile();
		if (hintIndex < 0 || hintIndex >= file.inlayHints.length)
			return false;
		final hint = file.inlayHints[hintIndex];
		final uri = hint.targetUri;
		if (uri == null || uri.isEmpty())
			return false;
		closeCompletions();
		clearCtrlHover();
		return navigateToLocation(uri, hint.targetLine, hint.targetCol);
	}

	function navigateToLocation(uri:String, line:Int, character:Int):Bool {
		final idx = workspace.findFileIndexByUri(uri);
		if (idx >= 0) {
			final offset = LspPositionCodec.toOffset(workspace.files[idx].document, line, character);
			jumpToProblem(idx, offset);
			return true;
		}
		if (uri.startsWith("file:///stdlib/")) {
			sendBridge(PlaygroundBridge.readFileMessage(uri, line, character));
			return true;
		}
		return false;
	}

	function applyDefinition(result:JsonValue):Void {
		final loc = LspClient.decodeDefinitionLocation(result);
		if (loc == null) {
			handleMissingDefinition();
			return;
		}
		final idx = workspace.findFileIndexByUri(loc.uri);
		if (idx >= 0) {
			final range = SemanticTokenCodec.decodeRange(workspace.files[idx].document, loc.rangeObj);
			if (range != null)
				jumpToProblem(idx, range.start);
			return;
		}
		final startObj = loc.rangeObj?.object("start");
		if (navigateToLocation(loc.uri, startObj?.int("line") ?? 0, startObj?.int("character") ?? 0))
			return;
		handleMissingDefinition();
	}

	function handleMissingDefinition():Void {
		final sym = PlaygroundPopups.extractWordAround(workspace.activeDocument(), workspace.selectionEnd);
		cursorDocsSymbol = sym;
		activeTab = Docs;
		final builtin = builtinDocsFor(sym);
		if (!builtin.isEmpty()) {
			cursorDocs = builtin;
			popups.toastText = '$sym is a compiler builtin — see Docs';
		} else {
			lastDocsOffset = -1;
			requestCursorDocs();
			popups.toastText = !sym.isEmpty() ? 'No source file for "$sym" — see Docs' : "No definition at cursor";
		}
		requestFrame();
	}

	function openStdlibFile(msg:JsonObject):Void {
		final uri = msg.string("uri") ?? "";
		final path = msg.string("path") ?? "";
		final text = msg.string("text") ?? "";
		if (uri.isEmpty() || path.isEmpty())
			return;
		final idx = workspace.openReadOnlyFile(uri, path, text);
		final offset = LspPositionCodec.toOffset(workspace.files[idx].document,
			msg.int("line") ?? 0, msg.int("character") ?? 0);
		jumpToProblem(idx, offset);
		popups.toastText = 'Opened stdlib/$path (read-only)';
	}

	function handleRunResult(msg:JsonObject):Void {
		final msgSeq = msg.int("runSeq") ?? 0;
		if (msgSeq > 0 && msgSeq != runSeq)
			return;
		final isAuto = msg.bool("auto") ?? autoRunInFlight;
		endRun();
		final outcome = PlaygroundBridge.runOutcome(msg);
		if (!outcome.ir.isEmpty())
			irText = outcome.ir;
		if (outcome.wasmBytes > 0) {
			wasmBytes = outcome.wasmBytes;
			wasmGzipBytes = outcome.wasmGzipBytes;
		}
		if (isAuto && !outcome.ok && preview.active) {
			// Don't clobber a live preview on a transient auto-run compile error.
			runStatus = outcome.status;
			return;
		}
		runStatus = outcome.status;
		outputLines = outcome.lines;
		if (outcome.preview) {
			preview.active = true;
			if (!isAuto || activeTab == Output)
				activeTab = Preview;
		} else if (outcome.ok) {
			// The page dropped its frame with this result.
			dropPreview();
		} else if (activeTab == Preview) {
			activeTab = Output;
		}
	}

	static function builtinDocsFor(sym:String):String {
		return switch sym {
			case "println":
				"prelude intrinsic function println(value:Any):Void\n\nFormats `value` (using Haxeon string interpolation formatting) and writes it to standard output followed by a newline.";
			case "print":
				"prelude intrinsic function print(value:Any):Void\n\nFormats `value` (using Haxeon string interpolation formatting) and writes it to standard output without a trailing newline.";
			case "Int":
				"builtin primitive Int (signed 32-bit integer)\n\nSupports `.abs()`, `.min()`, `.max()`, `.clamp()`, and `Int.parse(text, radix)` returning `Result<Int, ParseError>`.";
			case "Float":
				"builtin primitive Float (IEEE-754 64-bit float)\n\nSupports `.round()`, `.floor()`, `.ceil()`, `.sqrt()`, `.abs()`, `.toInt()`, and `Float.parse(text)` returning `Result<Float, ParseError>`.";
			case "Bool":
				"builtin primitive Bool (`true` | `false`)\n\nExhaustively matched in `switch` expressions and statements.";
			case "Void":
				"builtin type Void\n\nIndicates a function returns no value.";
			default:
				"";
		};
	}

	function sendBridge(payload:JsonValue):Void
		lsp.sendBridge(payload);

	static inline function field(name:String, value:JsonValue):JsonField
		return JsonField(name, value);

	static inline function obj(fields:Array<JsonField>):JsonValue
		return Object(JsonObject.of(fields));
}
