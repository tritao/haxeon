import LspClient;
import LspModels.HoverInfo;
import LspModels.LspPositionCodec;
import LspModels.OutputLine;
import LspModels.SemanticTokenCodec;
import PlaygroundBridge;
import PlaygroundFile.PanelTab;
import PlaygroundNavigation;
import PlaygroundPopups;
import PlaygroundState;
import PlaygroundWorkspace;
import Samples;
import std.json.JsonObject;
import std.json.JsonValue;

/**
 * Inbound bridge & LSP notification/reply handling and protocol request helpers extracted from `PlaygroundState`.
 */
class PlaygroundLspHandlers {
	public static function requestHoverAt(app:PlaygroundState, offset:Int, x:Float, y:Float):Void {
		if (!app.lspReady || app.popups.completionOpen || app.popups.optionsOpen || app.popups.pointerDown
			|| app.workspace.selectionStart != app.workspace.selectionEnd) {
			app.popups.hover = null;
			return;
		}
		final file = app.workspace.activeFile();
		final doc = file.document;
		if (offset < 0 || offset >= doc.codepointCount) {
			app.popups.hover = null;
			return;
		}
		if (app.popups.pendingHoverOffset == offset && app.popups.hover != null)
			return;
		app.popups.pendingHoverOffset = offset;
		app.popups.pendingHoverX = x;
		app.popups.pendingHoverY = y;
		app.popups.activeHoverRequestId = app.lsp.requestTextPosition("textDocument/hover", file.uri(), doc, offset,
			file.path);
	}

	/** DartPad-style live cursor docs lookup via LSP hover. */
	public static function requestCursorDocs(app:PlaygroundState):Void {
		if (!app.lspReady)
			return;
		final file = app.workspace.activeFile();
		final doc = file.document;
		final caret = app.workspace.selectionEnd.max(0).min(doc.codepointCount);
		if (app.lastDocsFile == file.path && app.lastDocsOffset == caret)
			return;
		app.lastDocsFile = file.path;
		app.lastDocsOffset = caret;
		app.cursorDocsSymbol = PlaygroundPopups.extractWordAround(doc, caret);
		app.activeDocsRequestId = app.lsp.requestTextPosition("textDocument/hover", file.uri(), doc, caret, file.path);
	}

	public static function requestDocumentHighlights(app:PlaygroundState):Void {
		if (!app.lspReady)
			return;
		final file = app.workspace.activeFile();
		final doc = file.document;
		final caret = app.workspace.selectionEnd.max(0).min(doc.codepointCount);
		final word = PlaygroundPopups.extractWordAround(doc, caret);
		if (word.isEmpty() || PlaygroundPopups.isKeyword(word)) {
			if (file.highlights.length > 0) {
				file.highlights = [];
				file.highlightsRevision = -1;
				app.presentationRevision++;
			}
			return;
		}
		app.activeHighlightRequestId = app.lsp.requestTextPosition("textDocument/documentHighlight", file.uri(), doc,
			caret, file.path);
	}

	public static function requestCodeActions(app:PlaygroundState, ?startOffset:Int, ?endOffset:Int):Void {
		if (!app.lspReady || app.workspace.activeFile().readOnly)
			return;
		final file = app.workspace.activeFile();
		final doc = file.document;
		var s = startOffset ?? app.workspace.selectionStart.min(app.workspace.selectionEnd);
		var e = endOffset ?? app.workspace.selectionStart.max(app.workspace.selectionEnd);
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
		app.closeCompletions();
		app.popups.hover = null;
		app.popups.activeCodeActionRequestId = app.lsp.requestCodeActions(file.uri(), doc, s, e, file.path);
	}

	public static function commitRename(app:PlaygroundState):Void {
		if (!app.popups.renameOpen || !app.lspReady)
			return;
		final nextName = app.popups.renameDraft.trim();
		final orig = app.popups.renameSymbol;
		if (nextName.isEmpty() || nextName == orig) {
			app.popups.cancelRename();
			return;
		}
		final file = app.workspace.findFileByPath(app.popups.renameTargetFile) ?? app.workspace.activeFile();
		final offset = app.popups.renameTargetOffset;
		app.popups.cancelRename();
		app.popups.activeRenameRequestId = app.lsp.requestRename(file.uri(), file.document, offset, nextName,
			file.path);
		app.requestFrame();
	}

	public static function requestDocumentSymbols(app:PlaygroundState):Void {
		if (!app.lspReady) {
			app.popups.toastText = "LSP is still starting…";
			app.requestFrame();
			return;
		}
		app.popups.dismissAll();
		app.nav.beginOutline();
		final file = app.workspace.activeFile();
		app.nav.activeSymbolsRequestId = app.lsp.requestDocumentSymbols(file.uri(), file.path);
		app.requestFrame();
	}

	public static function acceptOutlineSymbol(app:PlaygroundState, index:Int):Void {
		if (!app.nav.outlineOpen || index < 0 || index >= app.nav.outlineItems.length)
			return;
		final sym = app.nav.outlineItems[index];
		app.nav.closeOutline();
		final active = app.workspace.activeFile();
		active.unfoldContainingLine(active.document
			.paragraphIndexAtOffset(sym.start.max(0).min(active.document.codepointCount)));
		app.workspace.setSelection(sym.start, sym.end > sym.start ? sym.end : sym.start, true);
		app.presentationRevision++;
		app.requestCursorDocs();
		app.requestFrame();
	}

	public static function requestReferences(app:PlaygroundState):Void {
		if (!app.lspReady) {
			app.popups.toastText = "LSP is still starting…";
			app.requestFrame();
			return;
		}
		final file = app.workspace.activeFile();
		final doc = file.document;
		final caret = app.workspace.selectionEnd.max(0).min(doc.codepointCount);
		final sym = PlaygroundPopups.extractWordAround(doc, caret);
		app.nav.beginReferences(!sym.isEmpty() ? sym : "symbol");
		app.activeTab = Refs;
		if (app.embedMode)
			app.outputCollapsed = false;
		app.nav.activeReferencesRequestId = app.lsp.requestReferences(file.uri(), doc, caret, file.path);
		app.requestFrame();
	}

	public static function jumpToReference(app:PlaygroundState, index:Int):Void {
		if (index < 0 || index >= app.nav.references.length)
			return;
		final ref = app.nav.references[index];
		if (ref.fileIndex >= 0 && ref.fileIndex < app.workspace.files.length) {
			if (ref.fileIndex != app.workspace.activeFileIndex)
				app.switchFile(ref.fileIndex);
			final active = app.workspace.activeFile();
			final doc = active.document;
			final s = ref.start.max(0).min(doc.codepointCount);
			final e = ref.end.max(s).min(doc.codepointCount);
			active.unfoldContainingLine(doc.paragraphIndexAtOffset(s));
			app.workspace.setSelection(s, e, true);
			app.dismissPopups();
			app.requestCursorDocs();
			app.requestFrame();
			return;
		}
		navigateToLocation(app, ref.uri, ref.line, ref.column);
	}

	public static function acceptCompletion(app:PlaygroundState, index:Int):Void {
		if (!app.popups.completionOpen || index < 0 || index >= app.popups.completionItems.length)
			return;
		final item = app.popups.completionItems[index];
		final active = app.workspace.activeFile();
		if (active.readOnly)
			return;
		final doc = active.document;
		final docLen = doc.codepointCount;
		active.recordUndoBeforeEdit(app.workspace.selectionStart, app.workspace.selectionEnd);

		final mainStart = app.popups.completionPrefixStart.max(0).min(docLen);
		final wordEnd = PlaygroundPopups.findWordEnd(doc, mainStart);
		final mainEnd = app.workspace.selectionEnd.max(wordEnd).min(docLen);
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
		app.workspace.setSelection(nextPos, nextPos, true);
		app.popups.closeCompletions();
		if (appliedAdditional > 0 && !item.importHint.isEmpty())
			app.popups.toastText = 'Auto-imported ${item.importHint}';
		app.presentationRevision++;
		app.syncActiveDocumentChange();
		if (app.activeTab == Docs)
			app.requestCursorDocs();
		app.requestFrame();
	}

	/** Handles one JSON message delivered from the JS host / Web Worker. */
	public static function handleBridgeMessage(app:PlaygroundState, raw:String):Void {
		final parsed = PlaygroundBridge.parse(raw);
		if (parsed == null)
			return;
		final kind = parsed.string("type") ?? "";
		switch kind {
			case "workerReady":
				app.lspStatus = "Initializing LSP…";
				app.syncWorkspaceFilesToWorker();
				app.lsp.sendInitialize(PlaygroundState.WORKSPACE_URI);
			case "compilerReady":
				if (!app.autoRun)
					app.requestIrIfNeeded();
			case "workerReinitialized":
				app.lspReady = false;
				app.lspStatus = "Re-indexing LSP…";
				app.lsp.sendInitialize(PlaygroundState.WORKSPACE_URI);
			case "workerError":
				app.lspStatus = "LSP unavailable";
				// The error below must outlive the pending state.
				app.endRun();
				app.outputLines = [OutputLine(Stderr, parsed.string("message") ?? "Unknown worker error")];
			case "lsp":
				final payload = parsed.object("message");
				if (payload != null)
					handleLspMessage(app, payload);
			case "stdlibFile":
				openStdlibFile(app, parsed);
			case "warmResult":
				app.irLoading = false;
				final ir = parsed.string("ir") ?? "";
				if (!ir.isEmpty())
					app.irText = ir;
				final wb = parsed.int("wasmBytes") ?? 0;
				if (wb > 0) {
					app.wasmBytes = wb;
					app.wasmGzipBytes = parsed.int("wasmGzipBytes") ?? 0;
				}
			case "runCancelled":
				app.endRun();
			case "runResult":
				handleRunResult(app, parsed);
			case "loadShared":
				final shared = PlaygroundWorkspace.decodeSharedPayload(parsed);
				if (shared != null) {
					app.replaceWorkspaceFiles(shared.sampleId, shared.files);
					app.popups.toastText = "Loaded shared snippet from URL";
				}
			case "configure":
				final nextEmbed = parsed.bool("embed");
				if (nextEmbed != null)
					app.embedMode = nextEmbed;
				final nextTitle = parsed.string("title");
				if (nextTitle != null)
					app.embedTitle = nextTitle;
				final nextAutoRun = parsed.bool("autorun");
				if (nextAutoRun != null)
					app.autoRun = nextAutoRun;
				final nextAutoRunEnabled = parsed.bool("autoRunEnabled");
				if (nextAutoRunEnabled != null) {
					app.autoRunEnabled = nextAutoRunEnabled;
					if (!app.autoRunEnabled)
						app.cancelAutoRunTimer();
				}
				final shared = PlaygroundWorkspace.decodeSharedPayload(parsed);
				if (shared != null) {
					app.replaceWorkspaceFiles(shared.sampleId, shared.files);
				} else {
					final nextSample = parsed.string("sample");
					if (nextSample != null && !nextSample.isEmpty() && nextSample != app.workspace.sampleId)
						app.replaceWorkspaceFiles(nextSample, Samples.byId(nextSample).files);
				}
				if (app.autoRun && app.lspReady && !app.running) {
					app.autoRun = false;
					app.triggerRun();
				}
			case "previewStatus":
				app.preview.status = parsed.string("text") ?? "";
			case "previewMode":
				app.preview.setMode(app, parsed.bool("canvas") ?? false);
			case "previewFrame":
				app.preview.showFrame(parsed.int("slot") ?? 0, parsed.int("width") ?? 0, parsed.int("height") ?? 0);
			case "previewCursor":
				app.preview.setCursor(parsed.string("cursor") ?? "");
			case "toast":
				app.popups.toastText = parsed.string("text");
			case "theme":
				app.setTheme(parsed.string("theme") == "light");
			case _:
		}
		app.requestFrame();
	}

	public static function handleLspMessage(app:PlaygroundState, msg:JsonObject):Void {
		final method = msg.string("method");
		if (method != null) {
			if (method == "textDocument/publishDiagnostics") {
				final params = msg.object("params");
				if (params != null)
					applyDiagnostics(app, params);
			}
			return;
		}
		final reply = app.lsp.matchReply(msg);
		if (reply == null)
			return;
		final id = reply.id;
		final reqMethod = reply.method;
		final reqFile = reply.filePath;
		final result = reply.result;
		if (result == null) {
			handleNullLspReply(app, id, reqMethod, reqFile);
			return;
		}

		switch reqMethod {
			case "initialize":
				final caps = result.asObject()?.object("capabilities");
				final legend = caps?.object("semanticTokensProvider")?.object("legend")?.array("tokenTypes");
				if (legend != null) {
					app.semanticLegend = [];
					for (entry in legend) {
						final name = entry.asText();
						if (name != null)
							app.semanticLegend.push(name);
					}
				}
				app.lspReady = true;
				app.lspStatus = "LSP ready";
				app.lsp.sendNotification("initialized", PlaygroundState.obj([]));
				for (f in app.workspace.files)
					app.lsp.sendDidOpen(f.uri(), f.version, f.document.text);
				if (app.popups.pendingCompletionAfterReady)
					app.requestCompletion();
				app.requestSemanticTokens();
				app.requestCodeLenses();
				app.requestFoldingRanges();
				if (app.inlayHintsEnabled)
					app.requestInlayHints();
				if (app.activeTab == Docs)
					app.requestCursorDocs();
				if (app.autoRun) {
					app.autoRun = false;
					app.triggerRun();
				}
			case "textDocument/semanticTokens/full":
				if (id != app.activeSemanticRequestId)
					return;
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target == null)
					return;
				final data = result.asObject()?.array("data");
				if (data != null) {
					target.semanticTokens = SemanticTokenCodec.decode(target.document, data, app.semanticLegend);
					target.semanticRevision = target.document.revision;
					app.presentationRevision++;
				}
			case "textDocument/hover":
				final contents = result.asObject()?.field("contents");
				final text = SemanticTokenCodec.extractMarkup(contents).trim();
				if (id == app.popups.activeHoverRequestId) {
					if (!text.isEmpty() && !app.popups.pointerDown
						&& app.workspace.selectionStart == app.workspace.selectionEnd
						&& !app.popups.completionOpen && !app.popups.optionsOpen) {
						app.popups.hover = HoverInfo(app.popups.pendingHoverOffset, text,
							app.popups.pendingHoverX, app.popups.pendingHoverY);
					} else {
						app.popups.hover = null;
					}
				} else if (id == app.activeDocsRequestId) {
					app.cursorDocs = !text.isEmpty() ? text : builtinDocsFor(app.cursorDocsSymbol);
				}
			case "textDocument/completion":
				if (id != app.popups.activeCompletionRequestId)
					return;
				app.popups.applyCompletions(app.workspace.activeDocument(),
					app.workspace.selectionStart, app.workspace.selectionEnd, result);
			case "completionItem/resolve":
				if (id != app.popups.activeCompletionResolveRequestId)
					return;
				app.popups.applyCompletionResolve(app.workspace.activeDocument(), result);
			case "textDocument/signatureHelp":
				if (id != app.popups.activeSignatureRequestId)
					return;
				app.popups.signatureHelp = LspClient.decodeSignatureHelp(result);
			case "textDocument/formatting":
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target != null && app.workspace.applyFormattingEdits(target, result)
					&& target == app.workspace.activeFile()) {
					app.presentationRevision++;
					app.syncActiveDocumentChange();
					app.popups.toastText = 'Formatted ${target.path}';
				}
			case "textDocument/definition":
				applyDefinition(app, result);
			case "textDocument/documentHighlight":
				if (id != app.activeHighlightRequestId)
					return;
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target == null)
					return;
				target.highlights = LspClient.decodeDocumentHighlights(target.document, result);
				target.highlightsRevision = target.document.revision;
				app.presentationRevision++;
			case "textDocument/codeAction":
				if (id != app.popups.activeCodeActionRequestId)
					return;
				final parsed = LspClient.decodeCodeActions(uri -> app.workspace.findFileByUri(uri)?.document, result);
				if (parsed.length == 0) {
					app.popups.closeCodeActions();
					app.popups.toastText = "No code actions available here";
				} else {
					app.popups.showCodeActions(parsed);
				}
			case "textDocument/prepareRename":
				if (id != app.popups.activePrepareRenameRequestId)
					return;
				final resObj = result.asObject();
				final target = app.workspace.findFileByPath(app.popups.renameTargetFile) ?? app.workspace.activeFile();
				var sym = resObj?.string("placeholder") ?? "";
				if (sym.isEmpty()) {
					final rangeObj = resObj?.object("range") ?? resObj;
					final decoded = SemanticTokenCodec.decodeRange(target.document, rangeObj);
					if (decoded != null && decoded.end > decoded.start)
						sym = target.document.sliceCodepoints(decoded.start, decoded.end);
				}
				if (sym.isEmpty())
					app.popups.toastText = "Symbol at cursor cannot be renamed";
				else
					app.popups.openRename(sym);
			case "textDocument/rename":
				if (id != app.popups.activeRenameRequestId)
					return;
				final edits = LspClient.decodeWorkspaceEdit(uri -> app.workspace.findFileByUri(uri)?.document,
					result.asObject());
				final applied = app.applyWorkspaceEdits(edits);
				app.popups.toastText = applied > 0
					? 'Renamed symbol ($applied ${applied == 1 ? "edit" : "edits"})'
					: "Rename produced no edits (name may collide)";
			case "textDocument/inlayHint":
				if (id != app.activeInlayHintsRequestId)
					return;
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target == null)
					return;
				target.inlayHints = LspClient.decodeInlayHints(target.document, result);
				target.inlayHintsRevision = target.document.revision;
				app.presentationRevision++;
			case "textDocument/documentSymbol":
				if (id != app.nav.activeSymbolsRequestId)
					return;
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target == null)
					return;
				app.nav.applyOutline(PlaygroundNavigation.decodeDocumentSymbols(target.document, result));
			case "textDocument/references":
				if (id != app.nav.activeReferencesRequestId)
					return;
				app.nav.applyReferences(PlaygroundNavigation.decodeReferences(app.workspace.files, result));
			case "textDocument/codeLens":
				if (id != app.nav.activeCodeLensRequestId)
					return;
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target == null)
					return;
				target.codeLenses = PlaygroundNavigation.decodeCodeLenses(target.document, target.path, result);
				target.codeLensesRevision = target.document.revision;
			case "textDocument/foldingRange":
				if (id != app.activeFoldingRangesRequestId)
					return;
				final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
				if (target == null)
					return;
				target.foldingRanges = LspClient.decodeFoldingRanges(result);
				target.foldingRangesRevision = target.document.revision;
				target.pruneCollapsedFolds();
				app.presentationRevision++;
				app.onDiagnosticsSettled(id);
			case _:
		}
	}

	static function handleNullLspReply(app:PlaygroundState, id:Int, reqMethod:String, reqFile:Null<String>):Void {
		if (reqMethod == "textDocument/definition")
			handleMissingDefinition(app);
		else if (reqMethod == "textDocument/hover" && id == app.activeDocsRequestId)
			app.cursorDocs = builtinDocsFor(app.cursorDocsSymbol);
		else if (reqMethod == "textDocument/prepareRename" && id == app.popups.activePrepareRenameRequestId)
			app.popups.toastText = "Symbol at cursor cannot be renamed";
		else if (reqMethod == "textDocument/codeAction" && id == app.popups.activeCodeActionRequestId)
			app.popups.toastText = "No code actions at cursor";
		else if (reqMethod == "textDocument/documentSymbol" && id == app.nav.activeSymbolsRequestId)
			app.nav.applyOutline([]);
		else if (reqMethod == "textDocument/references" && id == app.nav.activeReferencesRequestId)
			app.nav.applyReferences([]);
		else if (reqMethod == "textDocument/codeLens" && id == app.nav.activeCodeLensRequestId) {
			final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
			if (target != null) {
				target.codeLenses = [];
				target.codeLensesRevision = target.document.revision;
			}
		} else if (reqMethod == "textDocument/foldingRange" && id == app.activeFoldingRangesRequestId) {
			final target = reqFile != null ? app.workspace.findFileByPath(reqFile) : app.workspace.activeFile();
			if (target != null) {
				target.foldingRanges = [];
				target.foldingRangesRevision = target.document.revision;
				app.presentationRevision++;
			}
			app.onDiagnosticsSettled(id);
		}
	}

	static function applyDiagnostics(app:PlaygroundState, params:JsonObject):Void {
		final uri = params.string("uri") ?? "";
		final target = app.workspace.findFileByUri(uri);
		if (target == null)
			return;
		final hadProblems = app.workspace.totalDiagnosticCount() > 0;
		target.diagnostics = LspClient.decodeDiagnostics(target.document, params.array("diagnostics"));
		final hasProblems = app.workspace.totalDiagnosticCount() > 0;
		if (hadProblems != hasProblems)
			app.problemsCollapsed = null;
		app.workspace.diagnosticsRevision++;
		app.presentationRevision++;
		app.onDiagnosticsSettled();
	}

	public static function navigateToInlayHint(app:PlaygroundState, hintIndex:Int):Bool {
		final file = app.workspace.activeFile();
		if (hintIndex < 0 || hintIndex >= file.inlayHints.length)
			return false;
		final hint = file.inlayHints[hintIndex];
		final uri = hint.targetUri;
		if (uri == null || uri.isEmpty())
			return false;
		app.closeCompletions();
		app.clearCtrlHover();
		return navigateToLocation(app, uri, hint.targetLine, hint.targetCol);
	}

	static function navigateToLocation(app:PlaygroundState, uri:String, line:Int, character:Int):Bool {
		final idx = app.workspace.findFileIndexByUri(uri);
		if (idx >= 0) {
			final offset = LspPositionCodec.toOffset(app.workspace.files[idx].document, line, character);
			app.jumpToProblem(idx, offset);
			return true;
		}
		if (uri.startsWith("file:///stdlib/")) {
			app.sendBridge(PlaygroundBridge.readFileMessage(uri, line, character));
			return true;
		}
		return false;
	}

	static function applyDefinition(app:PlaygroundState, result:JsonValue):Void {
		final loc = LspClient.decodeDefinitionLocation(result);
		if (loc == null) {
			handleMissingDefinition(app);
			return;
		}
		final idx = app.workspace.findFileIndexByUri(loc.uri);
		if (idx >= 0) {
			final range = SemanticTokenCodec.decodeRange(app.workspace.files[idx].document, loc.rangeObj);
			if (range != null)
				app.jumpToProblem(idx, range.start);
			return;
		}
		final startObj = loc.rangeObj?.object("start");
		if (navigateToLocation(app, loc.uri, startObj?.int("line") ?? 0, startObj?.int("character") ?? 0))
			return;
		handleMissingDefinition(app);
	}

	static function handleMissingDefinition(app:PlaygroundState):Void {
		final sym = PlaygroundPopups.extractWordAround(app.workspace.activeDocument(), app.workspace.selectionEnd);
		app.cursorDocsSymbol = sym;
		app.activeTab = Docs;
		final builtin = builtinDocsFor(sym);
		if (!builtin.isEmpty()) {
			app.cursorDocs = builtin;
			app.popups.toastText = '$sym is a compiler builtin — see Docs';
		} else {
			app.lastDocsOffset = -1;
			app.requestCursorDocs();
			app.popups.toastText = !sym.isEmpty() ? 'No source file for "$sym" — see Docs' : "No definition at cursor";
		}
		app.requestFrame();
	}

	static function openStdlibFile(app:PlaygroundState, msg:JsonObject):Void {
		final uri = msg.string("uri") ?? "";
		final path = msg.string("path") ?? "";
		final text = msg.string("text") ?? "";
		if (uri.isEmpty() || path.isEmpty())
			return;
		final idx = app.workspace.openReadOnlyFile(uri, path, text);
		final offset = LspPositionCodec.toOffset(app.workspace.files[idx].document,
			msg.int("line") ?? 0, msg.int("character") ?? 0);
		app.jumpToProblem(idx, offset);
		app.popups.toastText = 'Opened stdlib/$path (read-only)';
	}

	static function handleRunResult(app:PlaygroundState, msg:JsonObject):Void {
		final msgSeq = msg.int("runSeq") ?? 0;
		if (msgSeq > 0 && msgSeq != app.runSeq)
			return;
		final isAuto = msg.bool("auto") ?? app.autoRunInFlight;
		app.endRun();
		final outcome = PlaygroundBridge.runOutcome(msg);
		if (!outcome.ir.isEmpty())
			app.irText = outcome.ir;
		if (outcome.wasmBytes > 0) {
			app.wasmBytes = outcome.wasmBytes;
			app.wasmGzipBytes = outcome.wasmGzipBytes;
		}
		if (isAuto && !outcome.ok && app.preview.active) {
			// Don't clobber a live preview on a transient auto-run compile error.
			app.runStatus = outcome.status;
			return;
		}
		app.runStatus = outcome.status;
		app.outputLines = outcome.lines;
		if (outcome.preview) {
			app.preview.active = true;
			if (!isAuto || app.activeTab == Output)
				app.activeTab = Preview;
		} else if (outcome.ok) {
			// The page dropped its frame with this result.
			app.dropPreview();
		} else if (app.activeTab == Preview) {
			app.activeTab = Output;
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
}
