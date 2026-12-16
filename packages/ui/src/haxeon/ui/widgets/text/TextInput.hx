package haxeon.ui.widgets.text;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.State;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.TextRole;
import std.reactive.Signal;
import std.text.TextIndex;

private class TextInputState {
	public var text:String;
	public var anchor:Int = 0;
	public var caret:Int = 0;
	public var scrollX:Float = 0.0;
	public var dragging:Bool = false;
	public final version:Signal<Int>;
	public var layout:Null<TextLayout> = null;
	public var layoutFonts:Null<FontCollection> = null;
	public var layoutIsPlaceholder:Bool = false;
	public var contentOriginX:Float = 0.0;
	public var contentOriginY:Float = 0.0;
	public var contentWidth:Float = 0.0;

	public function new(initial:String) {
		text = initial;
		var end = codePointCount(initial);
		anchor = end;
		caret = end;
		version = new Signal(0);
	}

	public function dispose():Void {
		if (layout != null) {
			layout.dispose();
			layout = null;
		}
		layoutFonts = null;
	}

	public function bump():Void
		version.value = version.value + 1;

	public function syncExternal(next:String):Void {
		if (text == next) return;
		text = next;
		var max = codePointCount(next);
		if (anchor > max) anchor = max;
		if (caret > max) caret = max;
		if (next.isEmpty()) scrollX = 0.0;
	}

	public function selectionStart():Int
		return anchor < caret ? anchor : caret;

	public function selectionEnd():Int
		return anchor < caret ? caret : anchor;

	public function hasSelection():Bool
		return anchor != caret;

	public function selectedText():String {
		if (!hasSelection()) return "";
		return sliceCodePoints(text, selectionStart(), selectionEnd());
	}

	public function replaceRange(start:Int, end:Int, insertion:String):String {
		var clean = stripLineBreaks(insertion);
		var before = sliceCodePoints(text, 0, start);
		var after = sliceCodePoints(text, end, codePointCount(text));
		text = before + clean + after;
		var nextCaret = start + codePointCount(clean);
		anchor = nextCaret;
		caret = nextCaret;
		bump();
		return text;
	}

	public function ensureLayout(fonts:FontCollection, shown:String, style:TextStyle, paragraph:ParagraphStyle,
			color:Color, isPlaceholder:Bool):TextLayout {
		var current = layout;
		if (current != null && layoutFonts != fonts) {
			current.dispose();
			current = null;
			layout = null;
		}
		if (current == null) {
			current = TextLayout.create(fonts, shown, 1000000.0, style, paragraph);
			current.setColor(color);
			layout = current;
			layoutFonts = fonts;
			layoutIsPlaceholder = isPlaceholder;
			return current;
		}
		if (current.text != shown || current.textStyle != style || layoutIsPlaceholder != isPlaceholder) {
			current.update(shown, 1000000.0, style, paragraph);
			layoutIsPlaceholder = isPlaceholder;
		}
		current.setColor(color);
		return current;
	}

	public static function codePointCount(value:String):Int {
		var count = 0;
		for (_ in value.indices()) count++;
		return count;
	}

	public static function sliceCodePoints(value:String, start:Int, end:Int):String {
		if (start >= end) return "";
		var positions:Array<TextIndex> = [];
		for (index in value.indices()) positions.push(index);
		var stop = value.endIndex();
		positions.push(stop);
		var total = positions.length - 1;
		var s = start < 0 ? 0 : (start > total ? total : start);
		var e = end < s ? s : (end > total ? total : end);
		return value.slice(positions[s], positions[e]);
	}

	public static function stripLineBreaks(value:String):String {
		if (value == null || value.isEmpty()) return "";
		var out = new std.text.StringBuilder();
		for (cp in value.codePoints())
			if (cp != 10 && cp != 13) out.appendChar(cp);
		return out.toString();
	}
}

/**
 * Lightweight single-line text input backed directly by `TextLayout` and a plain `String`, without pulling in
 * the multi-line document editor stack (`TextField`, `TextEditorState`, `TextEditorLayout`, `haxeon.editor.*`).
 */
class TextInput implements View {
	static final FieldTags:Array<String> = ["text-field"];

	/** Stable widget key identifying this input among its siblings; required and never empty. */
	public final key:String;

	/** Current single-line text value. */
	public final value:String;

	/** Called with the updated text after every user edit. */
	public final onChange:Null<String->Void>;

	/** Called with the current text when the user presses Enter. */
	public final onSubmit:Null<String->Void>;

	/** Box layout style; defaults to a stretching single-line field when omitted. */
	public final style:LayoutStyle;

	/** Accessible name exposed to assistive technology. */
	public final label:Null<String>;

	/** Typography override; uses the theme's body style when null. */
	public final textStyle:Null<TextStyle>;

	/** Foreground text color override; uses the theme's primary text color when null. */
	public final textColor:Null<Color>;

	/** Muted hint shown while the input is empty. */
	public final placeholder:Null<String>;

	/** Whether edits are blocked while selection and copy remain available. */
	public final readOnly:Bool;

	/** Whether the input accepts focus and interaction. */
	public final enabled:Bool;

	/** Creates a lightweight single-line text input with stable `key` and initial `value`. */
	public function new(key:String,
			value:String = "",
			?onChange:String->Void,
			?style:LayoutStyle,
			?label:String,
			?textStyle:TextStyle,
			?textColor:Color,
			?placeholder:String,
			?onSubmit:String->Void,
			readOnly:Bool = false,
			enabled:Bool = true) {
		if (key == null || key.isEmpty()) throw "TextInput requires a non-empty key";
		this.key = key;
		this.value = value == null ? "" : value;
		this.onChange = onChange;
		this.onSubmit = onSubmit;
		this.style = style == null ? defaultStyle() : style;
		this.label = label;
		this.textStyle = textStyle;
		this.textColor = textColor;
		this.placeholder = placeholder;
		this.readOnly = readOnly;
		this.enabled = enabled;
	}

	/** Default layout style for a single-line text input. */
	public static function defaultStyle():LayoutStyle {
		var result = new LayoutStyle();
		result.width = LayoutAxis.stretch();
		result.height = LayoutAxis.fixed(36.0);
		result.padding = new Insets(10.0, 8.0, 10.0, 8.0);
		result.clipToParent = true;
		return result;
	}

	static function acquireState(context:BuildContext, id:haxeon.ui.core.WidgetId,
			initial:String):State<TextInputState> {
		if (context.stateStore.contains(id)) return context.existingState(id);
		var created = new TextInputState(initial);
		var cell = context.state(id, created);
		context.stateStore.onDispose(id, () -> created.dispose());
		return cell;
	}

	public function body(context:BuildContext):ViewRoot {
		return context.withScope(new Key(key), () -> {
			var id = context.rootId("text-input");
			var stateCell = acquireState(context, id, value);
			var state = stateCell.value;
			state.syncExternal(value);
			var _ = state.version.value;

			var authored = enabled ? StyleState.empty() : StyleState.Disabled;
			var root = context.styledLocal(id, LayoutVisualKind.Box,
				new StyleIdentity("text-field", key, key, null, FieldTags), style, authored);
			root.focusable = enabled;
			root.enabled = enabled;

			var focused = (context.interactionStates.read(id, StyleState.Focused).rawValue
				& StyleState.Focused.rawValue) != 0;
			var resolved = context.resolveTextRole(TextRole.Body, TextStyleOverride.fromTextStyle(textStyle));
			var paragraph = resolved.paragraphStyle.withWrap(TextWrap.None);
			var fgColor = textColor != null ? textColor : resolved.textColor;
			var placeholderColor = context.theme.tokens.textSecondary;
			var accent = context.theme.tokens.accent;
			var selectionColor = Color.rgba(accent.red, accent.green, accent.blue, 0.25);

			var showPlaceholder = state.text.isEmpty() && placeholder != null && !placeholder.isEmpty();
			var shownText = showPlaceholder ? (placeholder == null ? "" : placeholder) : state.text;
			var paintColor = showPlaceholder ? placeholderColor : fgColor;

			var fonts = context.fonts;
			if (fonts != null) state.ensureLayout(fonts, shownText, resolved.textStyle, paragraph, paintColor,
				showPlaceholder);

			var paintStyleBox = new LayoutStyle();
			paintStyleBox.width = LayoutAxis.stretch();
			paintStyleBox.height = LayoutAxis.stretch();
			paintStyleBox.clipToParent = true;
			var paintNode = context.createNode(context.rootId("paint"), LayoutVisualKind.Custom, paintStyleBox);
			paintNode.hitTestSelf = false;
			var paintKey = state.text + "|" + state.anchor + "|" + state.caret + "|" + (focused ? "1" : "0") + "|"
				+ state.scrollX + "|" + (showPlaceholder ? "p" : "t");
			paintNode.onPaint((canvas:Canvas, geometry:ResolvedLayoutItem) -> {
				state.contentOriginX = geometry.x;
				state.contentOriginY = geometry.y;
				state.contentWidth = geometry.width;
				var activeFonts = fonts;
				if (activeFonts == null || geometry.width <= 0.0 || geometry.height <= 0.0) return;
				var textLayout = state.ensureLayout(activeFonts, shownText, resolved.textStyle, paragraph, paintColor,
					showPlaceholder);
				var metrics = textLayout.measure();
				var textY = (geometry.height - metrics.height) * 0.5;
				if (textY < 0.0) textY = 0.0;

				var caretRect:Null<Rect> = null;
				if (focused && !showPlaceholder) {
					var caret = textLayout.caret(new TextPosition(state.caret, 0));
					var caretX = caret.x;
					if (caretX - state.scrollX > geometry.width - 2.0)
						state.scrollX = caretX - geometry.width + 2.0;
					else if (caretX - state.scrollX < 0.0)
						state.scrollX = caretX;
					if (state.scrollX < 0.0) state.scrollX = 0.0;
					var caretHeight = caret.ascender + caret.descender;
					if (caretHeight <= 0.0) caretHeight = metrics.height > 0.0
						? metrics.height : resolved.textStyle.fontSize;
					caretRect = new Rect(caretX - state.scrollX, textY + caret.y, 1.5, caretHeight);
					context.textInput.publishCaret(id,
						new Rect(geometry.x + caretRect.x, geometry.y + caretRect.y, caretRect.width,
						caretRect.height));
				}

				if (focused && state.hasSelection() && !showPlaceholder) {
					var rects = textLayout.selectionRects(new TextPosition(state.selectionStart(), 0),
						new TextPosition(state.selectionEnd(), 0));
					for (i in 0...rects.length) {
						var r = rects[i];
						canvas.fillRectIfPositive(new Rect(r.x - state.scrollX, textY + r.y, r.width, r.height),
							selectionColor);
					}
				}

				if (!shownText.isEmpty())
					canvas.drawText(textLayout, -state.scrollX, textY);

				if (caretRect != null)
					canvas.fillRectIfPositive(caretRect, accent);
			}, paintKey);
			root.add(paintNode);

			var onChangeCb = onChange;
			var onSubmitCb = onSubmit;
			var isReadOnly = readOnly;
			var isEnabled = enabled;
			inline function emitChange(next:String):Void {
				var cb = onChangeCb;
				if (cb != null) cb(next);
			}
			inline function hitOffset(x:Float):Int {
				var layout = state.layout;
				if (layout == null || state.layoutIsPlaceholder) return TextInputState.codePointCount(state.text);
				var localX = x - state.contentOriginX + state.scrollX;
				var pos = layout.hitTest(localX, 0.0);
				var offset = layout.offsetFromPosition(pos);
				var max = TextInputState.codePointCount(state.text);
				return offset < 0 ? 0 : (offset > max ? max : offset);
			}

			root.on(UiEventKind.Focus, _ -> {
				if (!isEnabled) return;
				context.textInput.activate(id);
				state.bump();
			});
			root.on(UiEventKind.Blur, _ -> {
				state.dragging = false;
				context.textInput.deactivate(id);
				state.bump();
			});
			root.on(UiEventKind.PointerDown, event -> {
				if (!isEnabled || event.button != 0) return;
				context.requestFocus(id);
				context.textInput.activate(id);
				var offset = hitOffset(event.x);
				if (event.modifiers.contains(UiModifier.Shift)) state.caret = offset;
				else {
					state.anchor = offset;
					state.caret = offset;
				}
				state.dragging = true;
				state.bump();
				event.stopPropagation();
			});
			root.on(UiEventKind.PointerMove, event -> {
				if (!isEnabled || !state.dragging) return;
				var offset = hitOffset(event.x);
				if (offset != state.caret) {
					state.caret = offset;
					state.bump();
				}
				event.stopPropagation();
			});
			root.on(UiEventKind.PointerUp, event -> {
				if (state.dragging) {
					state.dragging = false;
					event.stopPropagation();
				}
			});
			root.on(UiEventKind.PointerCancel, event -> {
				if (state.dragging) {
					state.dragging = false;
					event.stopPropagation();
				}
			});
			root.on(UiEventKind.TextInput, event -> {
				if (!isEnabled || isReadOnly || event.text == null || event.text.isEmpty()) return;
				var next = state.replaceRange(state.selectionStart(), state.selectionEnd(), event.text);
				emitChange(next);
				event.stopPropagation();
			});
			root.on(UiEventKind.KeyDown, event -> {
				if (!isEnabled) return;
				var primary = event.modifiers.contains(UiModifier.Control)
					|| event.modifiers.contains(UiModifier.Super);
				var shift = event.modifiers.contains(UiModifier.Shift);
				var total = TextInputState.codePointCount(state.text);
				if (primary && event.key == UiKey.A) {
					state.anchor = 0;
					state.caret = total;
					state.bump();
					event.stopPropagation();
				} else if (primary && event.key == UiKey.C) {
					if (state.hasSelection()) context.clipboard.writeText(state.selectedText());
					event.stopPropagation();
				} else if (primary && event.key == UiKey.X) {
					if (state.hasSelection()) {
						context.clipboard.writeText(state.selectedText());
						if (!isReadOnly) {
							var next = state.replaceRange(state.selectionStart(), state.selectionEnd(), "");
							emitChange(next);
						}
					}
					event.stopPropagation();
				} else if (primary && event.key == UiKey.V) {
					if (!isReadOnly) {
						context.clipboard.readText(answer -> {
							switch answer {
								case Ok(pasted) if (!pasted.isEmpty()):
									var next = state.replaceRange(state.selectionStart(), state.selectionEnd(), pasted);
									emitChange(next);
								default:
							}
						});
					}
					event.stopPropagation();
				} else {
					switch event.key {
						case UiKey.Backspace:
							if (!isReadOnly) {
								if (state.hasSelection()) {
									emitChange(state.replaceRange(state.selectionStart(), state.selectionEnd(), ""));
								} else if (state.caret > 0) {
									var prev = state.layout != null && !state.layoutIsPlaceholder
										? state.layout.previousGrapheme(state.caret) : state.caret - 1;
									emitChange(state.replaceRange(prev, state.caret, ""));
								}
								event.stopPropagation();
							}
						case UiKey.Delete:
							if (!isReadOnly) {
								if (state.hasSelection()) {
									emitChange(state.replaceRange(state.selectionStart(), state.selectionEnd(), ""));
								} else if (state.caret < total) {
									var nextPos = state.layout != null && !state.layoutIsPlaceholder
										? state.layout.nextGrapheme(state.caret) : state.caret + 1;
									emitChange(state.replaceRange(state.caret, nextPos, ""));
								}
								event.stopPropagation();
							}
						case UiKey.Left:
							var target = if (!shift && state.hasSelection()) state.selectionStart();
							else if (state.caret > 0)(state.layout != null && !state.layoutIsPlaceholder
								? state.layout.previousGrapheme(state.caret) : state.caret - 1);
							else 0;
							state.caret = target;
							if (!shift) state.anchor = target;
							state.bump();
							event.stopPropagation();
						case UiKey.Right:
							var target = if (!shift && state.hasSelection()) state.selectionEnd();
							else if (state.caret < total)(state.layout != null && !state.layoutIsPlaceholder
								? state.layout.nextGrapheme(state.caret) : state.caret + 1);
							else total;
							state.caret = target;
							if (!shift) state.anchor = target;
							state.bump();
							event.stopPropagation();
						case UiKey.Home:
							state.caret = 0;
							if (!shift) state.anchor = 0;
							state.bump();
							event.stopPropagation();
						case UiKey.End:
							state.caret = total;
							if (!shift) state.anchor = total;
							state.bump();
							event.stopPropagation();
						case UiKey.Enter:
							var cb = onSubmitCb;
							if (cb != null) cb(state.text);
							event.stopPropagation();
						case UiKey.Escape:
							if (state.hasSelection()) {
								state.anchor = state.caret;
								state.bump();
								event.stopPropagation();
							}
						default:
					}
				}
			});

			root.semantics = new Semantics(AccessibilityRole.TextField, label, state.text);
			return root;
		});
	}
}
