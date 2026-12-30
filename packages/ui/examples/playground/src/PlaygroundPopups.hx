import LspClient;
import LspModels.HoverInfo;
import LspModels.LspCodeAction;
import LspModels.LspCompletionItem;
import LspModels.SignatureHelpInfo;
import haxeon.editor.TextDocument;
import haxeon.ui.Rect;
import std.json.JsonValue;

/**
 * Owns transient UI popup, overlay, completion, hover, signature help, code action,
 * rename, ctrl-hover link, and toast state for the Haxeon playground.
 */
class PlaygroundPopups implements Observable {
	public var hover:Null<HoverInfo> = null;
	public var signatureHelp:Null<SignatureHelpInfo> = null;
	public var ctrlHoverStart:Int = -1;
	public var ctrlHoverEnd:Int = -1;
	public var ctrlHoverHintId:Int = -1;

	public var optionsOpen:Bool = false;
	@:unobservable public var optionsAnchor:Null<Rect> = null;
	public var toastText:Null<String> = null;

	public var codeActionsOpen:Bool = false;
	public var codeActions:Array<LspCodeAction> = [];
	public var codeActionSelected:Int = 0;

	public var renameOpen:Bool = false;
	public var renameSymbol:String = "";
	public var renameDraft:String = "";
	@:unobservable public var renameTargetOffset:Int = 0;
	@:unobservable public var renameTargetFile:String = "";

	public var completionOpen:Bool = false;
	public var completionLoading:Bool = false;
	public var completionItems:Array<LspCompletionItem> = [];
	public var completionSelected:Int = 0;
	public var completionAnchorOffset:Int = 0;
	public var completionPrefixStart:Int = 0;
	@:unobservable var completionAllItems:Array<LspCompletionItem> = [];
	@:unobservable var completionLine:Int = -1;
	@:unobservable var completionAfterDot:Bool = false;

	@:unobservable public var pendingHoverOffset:Int = -1;
	@:unobservable public var pendingHoverX:Float = 0.0;
	@:unobservable public var pendingHoverY:Float = 0.0;
	@:unobservable public var pointerDown:Bool = false;
	@:unobservable public var ctrlHeld:Bool = false;
	@:unobservable public var lastPointerOffset:Int = -1;
	@:unobservable public var lastPointerHintId:Int = -1;

	@:unobservable public var activeHoverRequestId:Int = -1;
	@:unobservable public var activeCompletionRequestId:Int = -1;
	@:unobservable public var activeCompletionResolveRequestId:Int = -1;
	@:unobservable public var activeCompletionResolveLabel:String = "";
	@:unobservable public var activeSignatureRequestId:Int = -1;
	@:unobservable public var activeCodeActionRequestId:Int = -1;
	@:unobservable public var activePrepareRenameRequestId:Int = -1;
	@:unobservable public var activeRenameRequestId:Int = -1;
	@:unobservable public var pendingCompletionAfterReady:Bool = false;

	public function new() {}

	/** Whether completion items have arrived and live filtering can run without a round-trip. */
	public function hasLoadedCompletions():Bool
		return completionAllItems.length > 0 && !completionLoading;

	/** Opens the completion popup immediately while awaiting the LSP reply. */
	public function beginCompletion(doc:TextDocument, caret:Int):Void {
		completionAnchorOffset = caret;
		completionPrefixStart = findWordStart(doc, caret);
		completionLine = doc.paragraphIndexAtOffset(caret);
		completionAfterDot = completionPrefixStart > 0
			&& doc.sliceCodepoints(completionPrefixStart - 1, completionPrefixStart) == ".";
		completionOpen = true;
		completionLoading = true;
		completionAllItems = [];
		hover = null;
	}

	/** Closes the active completion session and returns true if anything changed. */
	public function closeCompletions():Bool {
		activeCompletionRequestId = -1;
		activeCompletionResolveRequestId = -1;
		activeCompletionResolveLabel = "";
		if (!completionOpen && !completionLoading && completionItems.length == 0)
			return false;
		completionOpen = false;
		completionLoading = false;
		pendingCompletionAfterReady = false;
		completionItems = [];
		completionAllItems = [];
		completionSelected = 0;
		completionLine = -1;
		completionAfterDot = false;
		return true;
	}

	/** Stores LSP completion results and reconciles filtering against the current caret. */
	public function applyCompletions(doc:TextDocument, anchor:Int, focus:Int, result:JsonValue):Void {
		completionLoading = false;
		if (!completionOpen)
			return;
		final parsed = LspClient.decodeCompletions(doc, result);
		if (parsed.length == 0) {
			closeCompletions();
			return;
		}
		completionAllItems = parsed;
		completionSelected = 0;
		reconcileCompletions(doc, anchor, focus);
	}

	/** Merges a `completionItem/resolve` reply into the matching completion entry when still open. */
	public function applyCompletionResolve(doc:TextDocument, result:JsonValue):Bool {
		if (!completionOpen || activeCompletionResolveLabel.isEmpty())
			return false;
		final resolved = LspClient.decodeCompletionResolve(doc, result);
		if (resolved == null)
			return false;
		final targetLabel = activeCompletionResolveLabel;
		activeCompletionResolveLabel = "";
		var updated = false;
		for (i in 0...completionAllItems.length) {
			final cur = completionAllItems[i];
			if (cur.label != targetLabel)
				continue;
			final nextDetail = resolved.detail != null && !resolved.detail.isEmpty() ? resolved.detail : cur.detail;
			final nextDoc = !resolved.documentation.isEmpty() ? resolved.documentation : cur.documentation;
			final nextEdits = resolved.additionalTextEdits.length > 0
				? resolved.additionalTextEdits : cur.additionalTextEdits;
			final nextHint = !resolved.importHint.isEmpty() ? resolved.importHint : cur.importHint;
			completionAllItems[i] = LspCompletionItem(cur.label, cur.insertText, nextDetail, nextDoc,
				cur.kindLabel, cur.textEdit, nextEdits, nextHint, cur.rawData);
			updated = true;
		}
		if (updated) {
			final nextVisible = completionItems.copy();
			var visibleChanged = false;
			for (i in 0...nextVisible.length) {
				final cur = nextVisible[i];
				if (cur.label != targetLabel)
					continue;
				final nextDetail = resolved.detail != null && !resolved.detail.isEmpty() ? resolved.detail : cur.detail;
				final nextDoc = !resolved.documentation.isEmpty() ? resolved.documentation : cur.documentation;
				final nextEdits = resolved.additionalTextEdits.length > 0
					? resolved.additionalTextEdits : cur.additionalTextEdits;
				final nextHint = !resolved.importHint.isEmpty() ? resolved.importHint : cur.importHint;
				nextVisible[i] = LspCompletionItem(cur.label, cur.insertText, nextDetail, nextDoc,
					cur.kindLabel, cur.textEdit, nextEdits, nextHint, cur.rawData);
				visibleChanged = true;
			}
			if (visibleChanged)
				completionItems = nextVisible;
		}
		return updated;
	}

	/**
	 * Single source of truth for the active completion session lifecycle:
	 * stays open and live-filters while a collapsed caret remains inside `[completionPrefixStart, wordEnd]`
	 * on the same line (and after `.` if triggered by `.`), and dismisses immediately otherwise.
	 */
	public function reconcileCompletions(doc:TextDocument, anchor:Int, focus:Int):Void {
		if (!completionOpen)
			return;
		if (anchor != focus) {
			closeCompletions();
			return;
		}
		final len = doc.codepointCount;
		final caret = focus.max(0).min(len);
		if (completionPrefixStart < 0 || completionPrefixStart > len) {
			closeCompletions();
			return;
		}
		if (doc.paragraphIndexAtOffset(caret) != completionLine) {
			closeCompletions();
			return;
		}
		if (completionAfterDot
			&& (completionPrefixStart == 0
			|| doc.sliceCodepoints(completionPrefixStart - 1, completionPrefixStart) != ".")) {
			closeCompletions();
			return;
		}
		final wordEnd = findWordEnd(doc, completionPrefixStart);
		if (caret < completionPrefixStart || caret > wordEnd) {
			closeCompletions();
			return;
		}
		if (!completionLoading && completionAllItems.length > 0)
			filterCompletionItems(doc.sliceCodepoints(completionPrefixStart, caret));
	}

	function filterCompletionItems(rawPrefix:String):Void {
		final prefix = rawPrefix.toLowerCase();
		final filtered:Array<LspCompletionItem> = [];
		for (item in completionAllItems) {
			if (!prefix.isEmpty() && !item.label.toLowerCase().startsWith(prefix))
				continue;
			filtered.push(item);
			if (filtered.length >= 40)
				break;
		}
		completionItems = filtered;
		if (completionSelected >= filtered.length)
			completionSelected = 0;
		if (filtered.length == 0)
			closeCompletions();
	}

	/** Dismisses all transient popups and overlays; returns true if ctrl-hover underline changed. */
	public function dismissAll():Bool {
		closeCompletions();
		closeCodeActions();
		cancelRename();
		hover = null;
		signatureHelp = null;
		optionsOpen = false;
		return clearCtrlHover();
	}

	public function closeCodeActions():Void {
		codeActionsOpen = false;
		codeActions = [];
		codeActionSelected = 0;
	}

	public function showCodeActions(actions:Array<LspCodeAction>):Void {
		codeActions = actions;
		codeActionSelected = 0;
		codeActionsOpen = true;
	}

	public function beginRename(filePath:String, offset:Int):Void {
		closeCompletions();
		closeCodeActions();
		hover = null;
		renameTargetOffset = offset;
		renameTargetFile = filePath;
	}

	public function openRename(symbol:String):Void {
		renameSymbol = symbol;
		renameDraft = symbol;
		renameOpen = true;
	}

	public function cancelRename():Void {
		renameOpen = false;
		renameSymbol = "";
		renameDraft = "";
	}

	/** Clears ctrl-hover link underline and inlay hint highlight; returns true if state changed. */
	public function clearCtrlHover():Bool {
		if (ctrlHoverStart >= 0 || ctrlHoverEnd >= 0 || ctrlHoverHintId >= 0) {
			ctrlHoverStart = -1;
			ctrlHoverEnd = -1;
			ctrlHoverHintId = -1;
			return true;
		}
		return false;
	}

	/** Updates ctrl-hover modifier state; returns true if underline or hint highlight changed. */
	public function setCtrlHeld(doc:TextDocument, held:Bool):Bool {
		if (ctrlHeld == held)
			return false;
		ctrlHeld = held;
		if (held && lastPointerHintId >= 0 && !pointerDown && !optionsOpen)
			return updateCtrlHoverHint(lastPointerHintId, true);
		if (held && lastPointerOffset >= 0 && !pointerDown)
			return updateCtrlHover(doc, lastPointerOffset, true);
		if (!held)
			return clearCtrlHover();
		return false;
	}

	/** Updates ctrl-hover highlight on a clickable inlay hint pill; returns true if state changed. */
	public function updateCtrlHoverHint(targetId:Int, isCtrl:Bool):Bool {
		ctrlHeld = isCtrl;
		lastPointerHintId = targetId;
		if (!isCtrl || targetId < 0 || pointerDown || optionsOpen) {
			if (ctrlHoverHintId >= 0) {
				ctrlHoverHintId = -1;
				return true;
			}
			return false;
		}
		if (ctrlHoverHintId != targetId || ctrlHoverStart >= 0 || ctrlHoverEnd >= 0) {
			ctrlHoverStart = -1;
			ctrlHoverEnd = -1;
			ctrlHoverHintId = targetId;
			return true;
		}
		return false;
	}

	/** Updates ctrl-hover underline target range; returns true if underline range changed. */
	public function updateCtrlHover(doc:TextDocument, offset:Int, isCtrl:Bool):Bool {
		ctrlHeld = isCtrl;
		lastPointerOffset = offset;
		if (!isCtrl || pointerDown || optionsOpen)
			return clearCtrlHover();
		final len = doc.codepointCount;
		if (offset < 0 || offset >= len)
			return clearCtrlHover();
		var s = offset;
		while (s > 0 && isWordChar(doc.sliceCodepoints(s - 1, s)))
			s--;
		var e = offset;
		while (e < len && isWordChar(doc.sliceCodepoints(e, e + 1)))
			e++;
		if (e <= s)
			return clearCtrlHover();
		final word = doc.sliceCodepoints(s, e);
		final first = word.codePointAt(word.startIndex());
		final isIdentStart = (first >= "a".code && first <= "z".code)
			|| (first >= "A".code && first <= "Z".code)
			|| first == "_".code;
		if (!isIdentStart || isKeyword(word))
			return clearCtrlHover();
		if (ctrlHoverStart != s || ctrlHoverEnd != e) {
			ctrlHoverStart = s;
			ctrlHoverEnd = e;
			return true;
		}
		return false;
	}

	public static function isKeyword(word:String):Bool {
		return switch word {
			case "package", "import", "using", "class", "struct", "interface", "enum", "typedef", "abstract",
				"extends", "implements", "public", "private", "internal", "static", "inline", "final", "var",
				"function", "return", "if", "else", "for", "in", "while", "do", "switch", "case", "default",
				"break", "continue", "try", "catch", "throw", "defer", "scoped", "new", "this", "super",
				"true", "false", "null", "cast", "is", "extern", "async":
				true;
			default:
				false;
		};
	}

	public static function findWordStart(doc:TextDocument, offset:Int):Int {
		var i = offset;
		while (i > 0) {
			final ch = doc.sliceCodepoints(i - 1, i);
			if (!isWordChar(ch))
				break;
			i--;
		}
		return i;
	}

	public static function findWordEnd(doc:TextDocument, offset:Int):Int {
		final len = doc.codepointCount;
		var i = offset.max(0).min(len);
		while (i < len && isWordChar(doc.sliceCodepoints(i, i + 1)))
			i++;
		return i;
	}

	public static function extractWordAround(doc:TextDocument, offset:Int):String {
		final len = doc.codepointCount;
		if (len <= 0)
			return "";
		var probe = offset.max(0).min(len - 1);
		if (!isWordChar(doc.sliceCodepoints(probe, probe + 1)) && probe > 0)
			probe--;
		if (!isWordChar(doc.sliceCodepoints(probe, probe + 1)))
			return "";
		var start = probe;
		while (start > 0 && isWordChar(doc.sliceCodepoints(start - 1, start)))
			start--;
		var end = probe + 1;
		while (end < len && isWordChar(doc.sliceCodepoints(end, end + 1)))
			end++;
		return doc.sliceCodepoints(start, end);
	}

	public static function isInsideCallParens(doc:TextDocument, offset:Int):Bool {
		final len = doc.codepointCount;
		final pos = offset.max(0).min(len);
		if (pos <= 1)
			return false;
		final scanStart = (pos - 240).max(0);
		final slice = doc.sliceCodepoints(scanStart, pos);
		final start = slice.startIndex();
		var cursor = slice.endIndex();
		var depth = 0;
		var inSingle = false;
		var inDouble = false;
		while (!cursor.equals(start)) {
			cursor = slice.indexBefore(cursor);
			final cp = slice.codePointAt(cursor);
			if (cp == "'".code && !inDouble) {
				inSingle = !inSingle;
			} else if (cp == '"'.code && !inSingle) {
				inDouble = !inDouble;
			} else if (!inSingle && !inDouble) {
				if (cp == ")".code) {
					depth++;
				} else if (cp == "(".code) {
					if (depth == 0) {
						// Verify an identifier/type-arg precedes `(`, skipping keywords like `if (`, `for (`, `while (`.
						var j = cursor;
						var prevCp = -1;
						while (!j.equals(start)) {
							final before = slice.indexBefore(j);
							final c = slice.codePointAt(before);
							if (c != " ".code && c != "\t".code) {
								prevCp = c;
								break;
							}
							j = before;
						}
						if (prevCp < 0)
							return false;
						if (prevCp == ">".code)
							return true;
						if (!isWordCodePoint(prevCp))
							return false;
						final wEnd = j;
						while (!j.equals(start)) {
							final before = slice.indexBefore(j);
							if (!isWordCodePoint(slice.codePointAt(before)))
								break;
							j = before;
						}
						final word = slice.slice(j, wEnd);
						return word != "if" && word != "for" && word != "while" && word != "switch"
							&& word != "catch" && word != "return" && word != "function";
					}
					depth--;
				} else if (cp == ";".code || cp == "{".code || cp == "}".code) {
					return false;
				}
			}
		}
		return false;
	}

	public static function isWordChar(ch:String):Bool {
		if (ch.byteLength() != 1)
			return false;
		return isWordCodePoint(ch.codePointAt(ch.startIndex()));
	}

	static function isWordCodePoint(c:Int):Bool {
		return (c >= "a".code && c <= "z".code)
			|| (c >= "A".code && c <= "Z".code)
			|| (c >= "0".code && c <= "9".code)
			|| c == "_".code;
	}

	public static function stripSnippetPlaceholders(text:String):String {
		return text.replace("$0", "").replace("$1", "");
	}
}
