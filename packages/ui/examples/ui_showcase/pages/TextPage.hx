package pages;



import components.LiveCaption;
import components.LiveCaption.LiveReading;
import UiExplorer;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.TextEditorState;
import haxeon.ui.widgets.text.TextField;

/** Interactive text editing, multilingual shaping, selection and IME diagnostics. */
class TextPage {
	public static function build(explorer:UiExplorer, items:Array<KeyedView>):Void {
		explorer.pageHeading(items, "Text & Input",
			"Edit real text, exercise clipboard and focus traversal, and inspect the live IME transaction.");

		items.push(explorer.keyed("text-editors", new Row("text-editors", [explorer.keyed("latin-and-rtl",
			explorer.panel("latin-and-rtl-card", [explorer.keyed("heading", explorer.heading("Latin, Arabic & Hebrew")),
			explorer.keyed("latin-label", explorer.label("Display name · Enter submits")),
			explorer.keyed("latin", editor(explorer, "demo-name", explorer.state.controls.nameValue,
			"Display name", false, value -> {
				explorer.state.controls.nameValue = value;
			})),
				explorer.keyed("arabic-label", explorer.label("Arabic")),
				explorer.keyed("arabic", editor(explorer, "text-arabic", explorer.state.textArabicValue,
				"Arabic", false, value -> {
			explorer.state.textArabicValue = value;
		})),
			explorer.keyed("hebrew-label", explorer.label("Hebrew")),
			explorer.keyed("hebrew", editor(explorer, "text-hebrew", explorer.state.textHebrewValue,
			"Hebrew", false, value -> {
			explorer.state.textHebrewValue = value;
		}))])),
			explorer.keyed("cjk-and-emoji", explorer.panel("cjk-and-emoji-card",
			[explorer.keyed("heading", explorer.heading("Japanese, emoji & multiline")),
			explorer.keyed("japanese-label", explorer.label("Japanese")),
			explorer.keyed("japanese", editor(explorer, "text-japanese", explorer.state.textJapaneseValue,
			"Japanese", false, value -> {
			explorer.state.textJapaneseValue = value;
		})),
			explorer.keyed("emoji-label", explorer.label("Emoji")),
			explorer.keyed("emoji", editor(explorer, "text-emoji", explorer.state.textEmojiValue,
			"Emoji", false, value -> {
			explorer.state.textEmojiValue = value;
		})),
			explorer.keyed("notes-label", explorer.caption("Multilingual notes · ↑ / ↓ and Home / End are line-aware")),
			explorer.keyed("notes", editor(explorer, "demo-notes", explorer.state.controls.notesValue,
			"Multilingual notes", true, value -> {
			explorer.state.controls.notesValue = value;
		}))])),
			], explorer.rowStyle(14.0))));

		items.push(explorer.keyed("text-actions",
			explorer.panel("text-actions-card", [explorer.keyed("heading", explorer.heading("Clipboard & focus tests")),
			explorer.keyed("copy",
			explorer.caption("The buttons focus Display name before invoking the same shortcuts used by the platform keyboard.")),
			explorer.keyed("buttons", new Row("text-action-buttons",
			[explorer.keyed("copy-button", explorer.button("Copy", "text-copy", () -> {
				if (explorer.textCommand("Display name", UiKey.C))
					explorer.recordTextClipboardAction("Copy requested from Display name");
			})),
				explorer.keyed("cut-button", explorer.button("Cut", "text-cut", () -> {
			if (explorer.textCommand("Display name", UiKey.X))
				explorer.recordTextClipboardAction("Cut requested from Display name");
		})),
			explorer.keyed("paste-button", explorer.button("Paste", "text-paste", () -> {
			if (explorer.textCommand("Display name", UiKey.V))
				explorer.recordTextClipboardAction("Paste requested into Display name");
		})),
			explorer.keyed("select-button", explorer.button("Select all", "text-select-all", () -> {
			if (explorer.textCommand("Display name", UiKey.A))
				explorer.recordTextClipboardAction("Select all requested in Display name");
		}))], explorer.rowStyle(8.0))),
			explorer.keyed("focus-buttons", new Row("text-focus-buttons",
			[explorer.keyed("focus-latin", explorer.button("Focus Latin", "text-focus-latin", () -> {
			explorer.focusTextEditor("Display name");
		})),
			explorer.keyed("focus-notes", explorer.button("Focus notes", "text-focus-notes", () -> {
			explorer.focusTextEditor("Multilingual notes");
		}))], explorer.rowStyle(8.0))),
			explorer.keyed("tab-hint",
			explorer.caption("Tab order: Display name → Arabic → Hebrew → Japanese → Emoji → Multilingual notes. Shift+Tab reverses it.")),
			explorer.keyed("clipboard-status", explorer.label(explorer.state.textLastClipboardAction)),
			explorer.keyed("submit-status", explorer.label('Submit: ${explorer.state.textLastSubmit}'))])));

		items.push(explorer.keyed("text-diagnostics", explorer.panel("text-diagnostics-card", [
			explorer.keyed("heading", explorer.heading("Live Text / IME diagnostics")),
			explorer.keyed("copy", new LiveCaption(explorer, LiveReading.TextDiagnostics)),
			explorer.keyed("status", new LiveCaption(explorer, LiveReading.TextInputStatus))
		])));
	}

	static function editor(explorer:UiExplorer, key:String, value:String, label:String,
			multiline:Bool, onChange:String->Void):TextField {
		return new TextField(key, value, onChange, editorStyle(explorer, multiline ? 142.0 : 42.0), label,
			multiline:, onSubmit: multiline ? null : _ -> explorer.recordTextSubmit(label),
			onDiagnostics: explorer.recordTextDiagnostics);
	}

	static function editorStyle(explorer:UiExplorer, height:Float):LayoutStyle {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(height);
		style.padding = new Insets(11.0, 8.0, 11.0, 8.0);
		style.background = explorer.state.lightTheme
			? UiExplorer.color(0.92, 0.94, 0.98) : UiExplorer.color(0.09, 0.12, 0.18);
		style.radiusTopLeft = style.radiusTopRight = 5.0;
		style.radiusBottomLeft = style.radiusBottomRight = 5.0;
		return style;
	}

	/** The focused editor's diagnostics, as last sampled (LiveCaption). */
	public static function diagnosticsText(explorer:UiExplorer):String {
		var diagnostics:Null<TextEditorDiagnostics> = explorer.state.live.textDiagnostics;
		if (diagnostics == null)
			return "Focused editor: none\nSelection: —\nCaret offset: —\nComposition: —\nPreedit text: —\nCaret screen rect: —";
		var composition = diagnostics.compositionStart < 0
			? "none"
			: '${diagnostics.compositionStart}..${diagnostics.compositionEnd}';
		var caret = diagnostics.caretRect;
		var caretRect = caret == null ? "unresolved" : '${Std.int(caret.x)}, ${Std.int(caret.y)} '
			+ '${Std.int(caret.width)} × ${Std.int(caret.height)}';
		return 'Focused editor: ${diagnostics.label}\n'
			+ 'Selection: ${diagnostics.selectionStart}..${diagnostics.selectionEnd}\n'
			+ 'Caret offset: ${diagnostics.caretOffset}\n'
			+ 'Composition: $composition\n'
			+ 'Preedit text: "${diagnostics.compositionText}"\n'
			+ 'Caret screen rect: $caretRect';
	}

	/** The platform's text input, as last sampled (LiveCaption). */
	public static function textInputStatus(explorer:UiExplorer):String {
		var diagnostics:Null<TextEditorDiagnostics> = explorer.state.live.textDiagnostics;
		if (diagnostics != null)
			return 'Platform IME: ${diagnostics.platformSupported ? "supported" : "unsupported"} / '
				+ '${diagnostics.platformActive ? "active" : "inactive"}';
		var live = explorer.state.live;
		if (live.textInputChecked && !live.textInputSupported)
			return "Platform IME: unsupported / inactive. Unicode TextInput still edits the focused field.";
		if (live.textInputSupported)
			return "Platform IME: supported; focus an editor to activate composition updates.";
		return "Platform IME: not checked. Focus an editor, then try a native composition keyboard.";
	}
}
