package haxeon.ui.widgets.text;

import haxeon.platform.input.TextEdit;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.semantics.Semantics;
import nativekit.ffi.NativeKitTypes.TextEditAction;
#if !wasm
import std.process.Environment;
import std.process.OperatingSystem;
#end

/**
 * Minimal editable text target shared by platform text-input and accessibility handlers without depending on
 * `haxeon.editor`.
 */
internal interface EditableTextTarget {
	/** Returns the current document length in Unicode code points. */
	function textLength():Int;

	/** Inserts `value` at the current selection/caret, returning true when text or selection changed. */
	function insertText(value:String):Bool;

	/** Replaces `[start, end)` with `value`, returning true when text or selection changed. */
	function replaceTextRange(start:Int, end:Int, value:String):Bool;

	/** Sets the selection to `[start, end]`, returning true when selection changed. */
	function setSelectionRange(start:Int, end:Int):Bool;

	/** Applies a NativeKit IME/platform text-edit transaction, returning true when text, selection or composition changed. */
	function applyPlatformTextEdit(edit:TextEdit):Bool;

	#if wasm
	/** Publishes the current text, selection, composition and caret geometry to the platform text-input bridge. */
	function syncPlatformInput():Void;
	#end
}

/**
 * Shared platform text-input, IME composition, and accessibility-edit wiring for both lightweight `TextInput` and
 * multi-line `TextField` controls.
 */
internal class PlatformTextInput {
	/** Builds complete text-field semantics with focus, read-only, disabled, actions, and selection offsets. */
	public static function describeField(label:Null<String>, value:String, selectionStart:Int, selectionEnd:Int,
			enabled:Bool, readOnly:Bool, focused:Bool, multiline:Bool = false):Semantics {
		var states = AccessibilityState.empty();
		if (readOnly) states |= AccessibilityState.ReadOnly;
		if (!enabled) states |= AccessibilityState.Disabled;
		if (focused) states |= AccessibilityState.Focused;
		if (multiline) states |= AccessibilityState.Multiline;
		var actions = AccessibilityAction.Focus | AccessibilityAction.SetSelection;
		if (!readOnly) actions |= AccessibilityAction.SetValue;
		return Semantics(AccessibilityRole.TextField, label ?? "", value, states:, actions:, textStart: 0,
			selectionStart:, selectionEnd:);
	}

	/**
	 * Windows delivers Backspace/Delete as both a key event and a `TextEditAction.Delete` transaction; key handling
	 * owns deletion so the duplicate transaction is skipped.
	 */
	public static function shouldIgnoreDeleteEdit(edit:TextEdit):Bool {
		#if !wasm
		return Environment.operatingSystem() == OperatingSystem.Windows
			&& edit.action == TextEditAction.Delete;
		#else
		return false;
		#end
	}

	/**
	 * Connects `TextInput`, `TextEdit` (IME/paste/composition), `AccessibilitySetValue`, and
	 * `AccessibilitySetSelection` on `node` to `target`.
	 */
	public static function attach(node:RenderNode,
			target:EditableTextTarget,
			enabled:Bool,
			readOnly:Bool,
			escaping onTextChanged:() -> Void,
			escaping onStateChanged:() -> Void):Void {
		node.on(UiEventKind.TextInput, event -> {
			var text = event.text;
			if (!enabled || readOnly || text == null || text.isEmpty()) return;
			if (target.insertText(text)) onTextChanged();
			#if wasm
			// A character queued on the canvas may arrive right after focus activated the browser editor;
			// seed the browser editor's text and caret before the next key arrives.
			target.syncPlatformInput();
			#end
			event.stopPropagation();
		});
		node.on(UiEventKind.TextEdit, event -> {
			var edit = switch event.data {
				case Composition(edit): edit;
				default: null;
			};
			if (!enabled || readOnly || edit == null) return;
			if (shouldIgnoreDeleteEdit(edit)) return;
			if (target.applyPlatformTextEdit(edit)) onTextChanged();
			event.stopPropagation();
		});
		node.on(UiEventKind.AccessibilitySetValue, event -> {
			if (!enabled || readOnly) return;
			var text = event.text ?? "";
			if (target.replaceTextRange(0, target.textLength(), text)) onTextChanged();
			event.stopPropagation();
		});
		node.on(UiEventKind.AccessibilitySetSelection, event -> {
			var request = switch event.data {
				case Accessibility(action): action;
				default: null;
			};
			if (!enabled || request == null) return;
			if (target.setSelectionRange(request.selectionStart, request.selectionEnd)) onStateChanged();
			event.stopPropagation();
		});
	}
}
