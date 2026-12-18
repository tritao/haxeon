package testing;

import haxeon.platform.input.TextEdit;
import haxeon.ui.widgets.text.TextField.TextFieldState;

import haxeon.ui.widgets.text.TextField;

import UiExplorer;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.text.TextEditorState;
import nativekit.ffi.NativeKitTypes.TextEditAction;

/** Applies deterministic focus/selection requests after a page is submitted. */
class ExplorerFocusSequence {
	public static function applyAfterSubmit(explorer:UiExplorer):Void {
		var state = explorer.state;
		if (!state.smokeFocusTextField && state.visualFocusLabel == null)
			return;
		explorer.diagnosticStage = 4;
		state.smokeFocusTextField = false;
		// Visual cases keep their requested focus stable across browser capture frames.
		var targetLabel = state.visualFocusLabel;
		var selectTextArea = state.visualTextAreaSelection;
		var showComposition = state.visualTextComposition;
		state.visualTextAreaSelection = false;
		state.visualTextComposition = false;
		var focused = false;
		for (record in explorer.context.inspect())
			if (!focused && ((targetLabel != null && record.label == targetLabel)
				|| (targetLabel == null && record.role == AccessibilityRole.TextField))) {
				var widgetId = new WidgetId(record.id);
				focused = explorer.context.focusWidget(widgetId);
				if (focused && (selectTextArea || showComposition)) {
					var editorState:TextFieldState =
						explorer.context.mountState(widgetId, TextFieldState);
					var editor:TextEditorState = cast editorState.editor;
					if (selectTextArea && !editor.setSelection(6, 15))
						throw new Exception("UI visual test could not select TextArea text");
					if (showComposition) {
						editor.setSelection(15, 15);
						if (editor.selectionStart != 15 || editor.selectionEnd != 15)
							throw new Exception("UI visual test could not place composition caret");
						var composition = new TextEdit(TextEditAction.SetComposition, null,
							0, 0, 15, 15, 6, 15);
						editor.applyTextEdit(composition);
						if (editor.compositionStart != 6 || editor.compositionEnd != 15)
							throw new Exception("UI visual test could not set composition range");
					}
					editor.changed();
				}
			}
		if (!focused)
			throw new Exception("UI smoke test could not focus a TextField");
	}
}
