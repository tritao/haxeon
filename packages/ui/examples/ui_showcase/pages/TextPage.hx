package pages;

import UiExplorer;
import components.LiveCaption;
import components.LiveCaption.LiveReading;
import components.ShowcaseKit;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Shared;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.editing.EditHistory;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.TextEditorState;
import haxeon.ui.widgets.text.TextField;

/** Interactive multilingual text & notes playground with live metrics, undo/redo, and collapsible IME diagnostics. */
class TextPage {
	static inline final DEFAULT_NOTES = "مرحبا Haxeon — שלום — こんにちは 👋";
	static inline final RELEASE_NOTE_TEMPLATE =
		"Haxeon UI 0.4\n- Bidirectional editing and grapheme-aware cursor movement\n- Native clipboard and IME composition";
	static inline final MIXED_SCRIPTS_TEMPLATE =
		"English · العربية (RTL) · עברית (RTL)\n日本語テスト · 한국어 · Emoji clusters: 👩‍💻 🌍 ✨";

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Text & Input",
			"A multilingual text and notes playground with live grapheme/word counts, undo history, and collapsible IME diagnostics.");
		items.push(explorer.keyed("text-playground", TextPlayground(explorer)));
	}

	/** The focused editor's diagnostics, as the live readings show them (UiExplorer.sampleLiveReadings). */
	public static function diagnosticsText(diagnostics:Null<TextEditorDiagnostics>):String {
		if (diagnostics == null)
			return "Focused editor: none\nSelection: —\nCaret offset: —\nComposition: —\nPreedit text: —\nCaret screen rect: —";
		var composition = diagnostics.compositionStart < 0
			? "none"
			: '${diagnostics.compositionStart}..${diagnostics.compositionEnd}';
		var caret = diagnostics.caretRect;
		var caretRect = caret == null ? "unresolved" : '${caret.x.toInt()}, ${caret.y.toInt()} '
			+ '${caret.width.toInt()} × ${caret.height.toInt()}';
		return 'Focused editor: ${diagnostics.label}\n'
			+ 'Selection: ${diagnostics.selectionStart}..${diagnostics.selectionEnd}\n'
			+ 'Caret offset: ${diagnostics.caretOffset}\n'
			+ 'Composition: $composition\n'
			+ 'Preedit text: "${diagnostics.compositionText}"\n'
			+ 'Caret screen rect: $caretRect';
	}

	/** The platform's text input, as the live readings show it (UiExplorer.sampleLiveReadings). */
	public static function textInputStatus(diagnostics:Null<TextEditorDiagnostics>, checked:Bool,
			supported:Bool):String {
		if (diagnostics != null)
			return 'Platform IME: ${diagnostics.platformSupported ? "supported" : "unsupported"} / '
				+ '${diagnostics.platformActive ? "active" : "inactive"}';
		if (checked && !supported)
			return "Platform IME: unsupported / inactive. Unicode TextInput still edits the focused field.";
		if (supported)
			return "Platform IME: supported; focus an editor to activate composition updates.";
		return "Platform IME: not checked. Focus an editor, then try a native composition keyboard.";
	}

	@:allow(pages.TextPlayground)
	static function editor(explorer:UiExplorer, key:String, value:String, label:String,
			multiline:Bool, @:escaping onChange:String->Void):TextField {
		return TextField(value, onChange, editorStyle(explorer, multiline ? 142.0 : 42.0), label,
			multiline:, onSubmit: multiline ? null : _ -> explorer.recordTextSubmit(label),
			onDiagnostics: explorer.recordTextDiagnostics);
	}

	static function editorStyle(explorer:UiExplorer, height:Float):LayoutStyle {
		var style = LayoutStyle {
			width = LayoutAxis.grow(),
			height = LayoutAxis.fixed(height),
			padding = Insets(11.0, 8.0, 11.0, 8.0),
			background = explorer.state.lightTheme
				? UiExplorer.color(0.92, 0.94, 0.98) : UiExplorer.color(0.09, 0.12, 0.18)
		};
		style.radiusTopLeft = style.radiusTopRight = 5.0;
		style.radiusBottomLeft = style.radiusBottomRight = 5.0;
		return style;
	}

	@:allow(pages.TextPlayground)
	static function countGraphemes(text:String):Int {
		var count = 0;
		for (_ in text.graphemes())
			count++;
		return count;
	}

	@:allow(pages.TextPlayground)
	static function countWords(text:String):Int {
		var count = 0;
		var inWord = false;
		for (code in text.codePoints()) {
			var space = code == 32 || code == 9 || code == 10 || code == 13;
			if (space)
				inWord = false;
			else if (!inWord) {
				inWord = true;
				count++;
			}
		}
		return count;
	}

	@:allow(pages.TextPlayground)
	static function defaultNotes():String
		return DEFAULT_NOTES;

	@:allow(pages.TextPlayground)
	static function releaseNoteTemplate():String
		return RELEASE_NOTE_TEMPLATE;

	@:allow(pages.TextPlayground)
	static function mixedScriptsTemplate():String
		return MIXED_SCRIPTS_TEMPLATE;
}

private class TextPlaygroundState implements Observable {
	public final history:EditHistory = EditHistory(50);
	public var showDiagnostics:Bool = false;

	public function new() {}
}

private struct TextPlayground implements Stateful<TextPlaygroundState> implements Equatable {
	public static final Kind = StyleType("text-playground");

	final explorer:Shared<UiExplorer>;

	public function new(explorer:UiExplorer)
		this.explorer = Shared(explorer);

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):TextPlaygroundState
		return TextPlaygroundState();

	public function body(context:BuildContext, state:TextPlaygroundState):ViewRoot {
		var app = explorer.value;
		var notes = app.state.controls.notesValue;
		var chars = notes.length;
		var graphemes = TextPage.countGraphemes(notes);
		var words = TextPage.countWords(notes);
		var lines = notes.length == 0 ? 0 : notes.lines().length;

		var applyNotes = (label:String, next:String) -> {
			var before = app.state.controls.notesValue;
			if (next == before)
				return;
			var _ = state.history.apply(EditOperation(label, () -> {
				app.state.controls.notesValue = next;
			}, () -> {
				app.state.controls.notesValue = before;
			}));
		};

		var toolbarStyle = LayoutStyle {
			width = LayoutAxis.grow(),
			direction = LayoutDirection.LeftToRight,
			wrapMode = LayoutWrapMode.Wrap,
			rowGap = 8.0,
			columnGap = 8.0
		};

		var diagnosticsChildren:Array<Keyed> = [app.keyed("toggle", ShowcaseKit.button(app,
			state.showDiagnostics ? "Hide IME & clipboard diagnostics" : "Show IME & clipboard diagnostics",
			"text-diagnostics-toggle", () -> {
				state.showDiagnostics = !state.showDiagnostics;
			}, state.showDiagnostics, true,
				state.showDiagnostics ? IconName.ChevronDown : IconName.ChevronRight))];
		if (state.showDiagnostics) {
			diagnosticsChildren.push(app.keyed("copy",
				app.caption("The buttons focus Display name before invoking the same shortcuts used by the platform keyboard.")));
			diagnosticsChildren.push(app.keyed("buttons",
				Row([app.keyed("copy-button", app.button("Copy", "text-copy", () -> {
					if (app.textCommand("Display name", UiKey.C))
						app.recordTextClipboardAction("Copy requested from Display name");
				})),
					app.keyed("cut-button", app.button("Cut", "text-cut", () -> {
				if (app.textCommand("Display name", UiKey.X))
					app.recordTextClipboardAction("Cut requested from Display name");
			})),
				app.keyed("paste-button", app.button("Paste", "text-paste", () -> {
				if (app.textCommand("Display name", UiKey.V))
					app.recordTextClipboardAction("Paste requested into Display name");
			})),
				app.keyed("select-button", app.button("Select all", "text-select-all", () -> {
				if (app.textCommand("Display name", UiKey.A))
					app.recordTextClipboardAction("Select all requested in Display name");
			}))], app.rowStyle(8.0))));
			diagnosticsChildren.push(app.keyed("focus-buttons",
				Row([app.keyed("focus-latin", app.button("Focus Latin", "text-focus-latin", () -> {
					app.focusTextEditor("Display name");
				})),
					app.keyed("focus-notes", app.button("Focus notes", "text-focus-notes", () -> {
				app.focusTextEditor("Multilingual notes");
			}))], app.rowStyle(8.0))));
			diagnosticsChildren.push(app.keyed("tab-hint",
				app.caption("Tab order: Display name → Arabic → Hebrew → Japanese → Emoji → Multilingual notes. Shift+Tab reverses it.")));
			diagnosticsChildren.push(app.keyed("clipboard-status", app.label(app.state.textLastClipboardAction)));
			diagnosticsChildren.push(app.keyed("submit-status", app.label('Submit: ${app.state.textLastSubmit}')));
			diagnosticsChildren.push(app.keyed("ime-heading", app.heading("Live Text / IME diagnostics")));
			diagnosticsChildren.push(app.keyed("ime-copy", LiveCaption(app, LiveReading.TextDiagnostics)));
			diagnosticsChildren.push(app.keyed("ime-status", LiveCaption(app, LiveReading.TextInputStatus)));
		}

		var rootStyle = LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fit(), childGap = 14.0};
		return Column([app.keyed("text-editors", Row([app.keyed("latin-and-rtl",
			app.panel("latin-and-rtl-card", [app.keyed("heading", app.heading("Latin, Arabic & Hebrew")),
			app.keyed("latin-label", app.label("Display name · Enter submits")),
			app.keyed("latin", TextPage.editor(app, "demo-name", app.state.controls.nameValue,
			"Display name", false, value -> {
				app.state.controls.nameValue = value;
			})),
				app.keyed("arabic-label", app.label("Arabic")),
				app.keyed("arabic", TextPage.editor(app, "text-arabic", app.state.textArabicValue,
				"Arabic", false, value -> {
			app.state.textArabicValue = value;
		})),
			app.keyed("hebrew-label", app.label("Hebrew")),
			app.keyed("hebrew", TextPage.editor(app, "text-hebrew", app.state.textHebrewValue,
			"Hebrew", false, value -> {
			app.state.textHebrewValue = value;
		}))])),
			app.keyed("cjk-and-emoji",
			app.panel("cjk-and-emoji-card", [app.keyed("heading", app.heading("Japanese, emoji & notes")),
			app.keyed("japanese-label", app.label("Japanese")),
			app.keyed("japanese", TextPage.editor(app, "text-japanese", app.state.textJapaneseValue,
			"Japanese", false, value -> {
			app.state.textJapaneseValue = value;
		})),
			app.keyed("emoji-label", app.label("Emoji")),
			app.keyed("emoji", TextPage.editor(app, "text-emoji", app.state.textEmojiValue,
			"Emoji", false, value -> {
			app.state.textEmojiValue = value;
		})),
			app.keyed("notes-label",
			app.caption("Multilingual notes · ↑ / ↓ and Home / End are line-aware")),
			app.keyed("notes", TextPage.editor(app, "demo-notes", notes,
			"Multilingual notes", true, value -> {
			applyNotes("Edit notes", value);
		})),
			app.keyed("notes-metrics",
			app.caption('$graphemes graphemes · $chars UTF-16 units · $words words · $lines lines')),
			app.keyed("notes-actions", Row([app.keyed("undo", ShowcaseKit.button(app, "Undo", "notes-undo", () -> {
				state.history.undo();
			}, false, state.history.canUndo)),
				app.keyed("redo", ShowcaseKit.button(app, "Redo", "notes-redo", () -> {
			state.history.redo();
		}, false, state.history.canRedo)),
			app.keyed("preset-default", app.button("Multilingual", "notes-preset-default", () -> {
			applyNotes("Load multilingual preset", TextPage.defaultNotes());
		})),
			app.keyed("preset-release", app.button("Release note", "notes-preset-release", () -> {
			applyNotes("Load release note", TextPage.releaseNoteTemplate());
		})),
			app.keyed("preset-scripts", app.button("Mixed scripts", "notes-preset-scripts", () -> {
			applyNotes("Load mixed scripts", TextPage.mixedScriptsTemplate());
		})),
			app.keyed("clear", app.button("Clear", "notes-clear", () -> {
			applyNotes("Clear notes", "");
		}))], toolbarStyle))]))], app.rowStyle(14.0))),
			app.keyed("text-diagnostics", app.panel("text-diagnostics-card", diagnosticsChildren))],
			rootStyle).build(context);
	}
}
