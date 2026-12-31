import EditorCommands;
import PlaygroundState;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;

/**
 * Global playground shortcuts, editor commands and popup navigation, on the root view's `modifier`. Everything listens
 * in the capture phase, so it runs before the focused widget, along with the pointer and Ctrl state popups depend on.
 */
function attach(modifier:RootModifier, app:PlaygroundState):Void {
	modifier.on(UiEventKind.KeyDown, event -> {
		if (isCtrlOrSuperKey(event.key))
			app.setCtrlHeld(true);
		handleKey(app, event, false);
	}, UiEventPhase.Capture);
	modifier.on(UiEventKind.KeyRepeat, event -> handleKey(app, event, true), UiEventPhase.Capture);
	modifier.on(UiEventKind.KeyUp, event -> {
		if (isCtrlOrSuperKey(event.key))
			app.setCtrlHeld(false);
	}, UiEventPhase.Capture);
	modifier.on(UiEventKind.Blur, _ -> {
		app.setCtrlHeld(false);
	}, UiEventPhase.Capture);
	modifier.on(UiEventKind.PointerDown, _ -> {
		app.popups.pointerDown = true;
		app.popups.hover = null;
	}, UiEventPhase.Capture);
	modifier.on(UiEventKind.PointerUp, _ -> {
		app.popups.pointerDown = false;
	}, UiEventPhase.Capture);
	modifier.on(UiEventKind.PointerCancel, _ -> {
		app.popups.pointerDown = false;
	}, UiEventPhase.Capture);
}

function handleKey(app:PlaygroundState, event:UiEvent, isRepeat:Bool):Void {
	final ctrl = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
	final shift = event.modifiers.contains(UiModifier.Shift);
	final alt = event.modifiers.contains(UiModifier.Alt);
	if (event.key == UiKey.Escape
		&& (app.popups.completionOpen || app.popups.codeActionsOpen || app.popups.renameOpen || app.nav.outlineOpen
		|| app.popups.hover != null || app.popups.signatureHelp != null || app.popups.optionsOpen)) {
		app.dismissPopups();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	// While the Outline quick-pick is open, intercept navigation keys and let typing flow to its filter field.
	if (app.nav.outlineOpen) {
		if (event.key == UiKey.Down) {
			app.nav.moveOutlineSelection(1);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.Up) {
			app.nav.moveOutlineSelection(-1);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.PageDown) {
			app.nav.moveOutlineSelection(6);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.PageUp) {
			app.nav.moveOutlineSelection(-6);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (!isRepeat && event.key == UiKey.Enter && app.nav.outlineItems.length > 0) {
			app.acceptOutlineSymbol(app.nav.outlineSelected);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		return;
	}
	// While the Rename popup input is open, let typing/Enter flow directly to its TextField.
	if (app.popups.renameOpen)
		return;
	if (app.popups.codeActionsOpen && app.popups.codeActions.length > 0) {
		final count = app.popups.codeActions.length;
		if (event.key == UiKey.Down) {
			app.popups.codeActionSelected = (app.popups.codeActionSelected + 1) % count;
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.Up) {
			app.popups.codeActionSelected = (app.popups.codeActionSelected + count - 1) % count;
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (!isRepeat && (event.key == UiKey.Tab || event.key == UiKey.Enter)) {
			app.acceptCodeAction(app.popups.codeActionSelected);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}
	if (app.popups.completionOpen && app.popups.completionItems.length > 0) {
		final count = app.popups.completionItems.length;
		if (event.key == UiKey.Down) {
			app.popups.completionSelected = (app.popups.completionSelected + 1) % count;
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.Up) {
			app.popups.completionSelected = (app.popups.completionSelected + count - 1) % count;
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.PageDown) {
			app.popups.completionSelected = (app.popups.completionSelected + 6).min(count - 1);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (event.key == UiKey.PageUp) {
			app.popups.completionSelected = (app.popups.completionSelected - 6).max(0);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
		if (!isRepeat && (event.key == UiKey.Tab || event.key == UiKey.Enter)) {
			app.acceptCompletion(app.popups.completionSelected);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}

	// Unified Undo / Redo (Ctrl+Z, Ctrl+Shift+Z, Ctrl+Y).
	if (ctrl && !alt && event.key == UiKey.Z) {
		if (shift ? app.redo() : app.undo()) {
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}
	if (ctrl && !alt && !shift && event.key == UiKey.Y) {
		if (app.redo()) {
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}

	// Standard IDE code-editor shortcuts (editable files only).
	final activeFile = app.workspace.activeFile();
	if (!activeFile.readOnly) {
		final doc = activeFile.document;
		final prevS = app.workspace.selectionStart;
		final prevE = app.workspace.selectionEnd;

		// Tab / Shift+Tab: indent / outdent instead of jumping focus out of the code editor.
		if (!ctrl && !alt && event.key == UiKey.Tab) {
			if (shift)
				app.applyCommandResult(prevS, prevE, EditorCommands.outdent(doc, prevS, prevE));
			else
				app.applyCommandResult(prevS, prevE, EditorCommands.indent(doc, prevS, prevE), "\t");
			event.preventDefault();
			event.stopPropagation();
			return;
		}

		// Ctrl+/: toggle line comment.
		if (ctrl && !alt && event.key == UiKey.Slash && !isRepeat) {
			app.applyCommandResult(prevS, prevE, EditorCommands.toggleLineComment(doc, prevS, prevE));
			event.preventDefault();
			event.stopPropagation();
			return;
		}

		// Alt+Up / Alt+Down: move line(s); Shift+Alt+Up / Down: duplicate line(s).
		if (alt && !ctrl && (event.key == UiKey.Up || event.key == UiKey.Down)) {
			final next = shift
				? EditorCommands.duplicateLines(doc, prevS, prevE, event.key == UiKey.Down)
				: EditorCommands.moveLines(doc, prevS, prevE, event.key == UiKey.Up ? -1 : 1);
			app.applyCommandResult(prevS, prevE, next);
			event.preventDefault();
			event.stopPropagation();
			return;
		}

		// Ctrl+Shift+K: delete current/selected line(s).
		if (ctrl && shift && !alt && event.key == UiKey.K) {
			app.applyCommandResult(prevS, prevE, EditorCommands.deleteLines(doc, prevS, prevE));
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}

	// Ctrl+Shift+[ / Ctrl+Shift+]: fold / unfold range at cursor (works in read-only stdlib tabs too).
	if (ctrl && shift && !alt && event.key == UiKey.LeftBracket && !isRepeat) {
		if (app.foldAtCursor()) {
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}
	if (ctrl && shift && !alt && event.key == UiKey.RightBracket && !isRepeat) {
		if (app.unfoldAtCursor()) {
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}

	// Ctrl+D: select word under cursor (works in read-only stdlib tabs too).
	if (ctrl && !shift && !alt && event.key == UiKey.D && !isRepeat) {
		final word = EditorCommands.selectWord(app.workspace.activeDocument(), app.workspace.selectionEnd);
		if (word != null) {
			app.applyCommandResult(app.workspace.selectionStart, app.workspace.selectionEnd, word);
			event.preventDefault();
			event.stopPropagation();
			return;
		}
	}

	if (isRepeat)
		return;
	if (ctrl && shift && event.key == UiKey.Space) {
		app.requestSignatureHelp();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (ctrl && event.key == UiKey.Space) {
		app.requestCompletion();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (ctrl && event.key == UiKey.Enter) {
		app.triggerRun();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (ctrl && !alt && ((shift && event.key == UiKey.F) || (!shift && event.key == UiKey.S))) {
		app.requestFormatting();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (ctrl && !alt && !shift && event.key == UiKey.Period) {
		app.requestCodeActions();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (event.key == UiKey.F2) {
		app.requestPrepareRename();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (ctrl && shift && !alt && event.key == UiKey.O) {
		app.requestDocumentSymbols();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (shift && !ctrl && !alt && event.key == UiKey.F12) {
		app.requestReferences();
		event.preventDefault();
		event.stopPropagation();
		return;
	}
	if (event.key == UiKey.F12) {
		app.requestDefinition();
		event.preventDefault();
		event.stopPropagation();
	}
}

function isCtrlOrSuperKey(key:UiKey):Bool {
	return key == UiKey.LeftControl || key == UiKey.RightControl || key == UiKey.LeftSuper || key == UiKey.RightSuper;
}
