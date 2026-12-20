package haxeon.ui.widgets.text;

import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.FontCollection;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.TextLayout;
import haxeon.ui.TextLayout.TextPosition;
import haxeon.ui.TextStyle;
import haxeon.ui.TextStyle.ParagraphStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Handler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import std.reactive.Signal;

/**
 * The editing state of one mounted `TextInput` (ADR 0044): its text, selection, scroll and text layout, released when the
 * input unmounts.
 */
class TextInputState implements Disposable {
	internal var text:String;
	/** The caller's value this state last took: a description bringing another one replaces the user's text. */
	var external:String;
	internal var anchor:Int = 0;
	internal var caret:Int = 0;
	internal var scrollX:Float = 0.0;
	internal var dragging:Bool = false;
	internal final version:Signal<Int>;
	internal var layout:Null<TextLayout> = null;
	internal var layoutFonts:Null<FontCollection> = null;
	internal var layoutIsPlaceholder:Bool = false;
	internal var contentOriginX:Float = 0.0;
	internal var contentOriginY:Float = 0.0;
	internal var contentWidth:Float = 0.0;
	internal var contentHeight:Float = 0.0;

	internal function new(initial:String) {
		text = initial;
		external = initial;
		var end = codePointCount(initial);
		anchor = end;
		caret = end;
		version = Signal(0);
	}

	public function dispose():Void {
		if (layout != null) {
			layout.dispose();
			layout = null;
		}
		layoutFonts = null;
	}

	internal function bump():Void
		version.value = version.value + 1;

	/** Takes the caller's `next` if it differs from the value last taken; the user's edits stay otherwise. */
	internal function adopt(next:String):Void {
		if (next == external) return;
		external = next;
		if (text == next) return;
		text = next;
		var max = codePointCount(next);
		if (anchor > max) anchor = max;
		if (caret > max) caret = max;
		if (next.isEmpty()) scrollX = 0.0;
	}

	internal function selectionStart():Int
		return anchor < caret ? anchor : caret;

	internal function selectionEnd():Int
		return anchor < caret ? caret : anchor;

	internal function hasSelection():Bool
		return anchor != caret;

	internal function selectedText():String {
		if (!hasSelection()) return "";
		return sliceCodePoints(text, selectionStart(), selectionEnd());
	}

	internal function replaceRange(start:Int, end:Int, insertion:String):String {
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

	internal function ensureLayout(fonts:FontCollection, shown:String, style:TextStyle, paragraph:ParagraphStyle,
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

	internal static inline function codePointCount(value:String):Int
		return value.codePointCount();

	internal static function sliceCodePoints(value:String, start:Int, end:Int):String {
		if (start >= end) return "";
		var s = start < 0 ? 0 : start;
		var stop = value.endIndex();
		var startIdx = stop;
		var endIdx = stop;
		var current = 0;
		for (index in value.indices()) {
			if (current == s) startIdx = index;
			if (current == end) {
				endIdx = index;
				break;
			}
			current++;
		}
		return startIdx == endIdx ? "" : value.slice(startIdx, endIdx);
	}

	internal static function stripLineBreaks(value:String):String {
		if (value == null || value.isEmpty()) return "";
		var out = std.text.StringBuilder();
		for (cp in value.codePoints())
			if (cp != 10 && cp != 13) out.appendChar(cp);
		return out.toString();
	}
}

/**
 * Lightweight single-line text input backed directly by `TextLayout` and a plain `String`, without pulling in
 * the multi-line document editor stack (`TextField`, `TextEditorState`, `TextEditorLayout`, `haxeon.editor.*`).
 * It shows the user's edits at once and reports each through `onChange`; a description with another `value` than the
 * last one replaces the text.
 */
struct TextInput implements Stateful<TextInputState> implements Equatable {
	/** The kind of component it is, "text-input". */
	public static final Kind = StyleType("text-input");

	/** The ID style rules select it by, or null. */
	public final styleId:Null<String>;



	/** The caller's text: the input takes it when it mounts and whenever it differs from the last description's. */
	public final value:String;

	/** Called with the updated text after every user edit. */
	public final onChange:Null<Handler<String->Void>>;

	/** Called with the current text when the user presses Enter. */
	public final onSubmit:Null<Handler<String->Void>>;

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
	public function new(value:String = "",
			?onChange:String->Void,
			?style:LayoutStyle,
			?label:String,
			?textStyle:TextStyle,
			?textColor:Color,
			?placeholder:String,
			?onSubmit:String->Void,
			readOnly:Bool = false,
			enabled:Bool = true, ?styleId:String) {
		this.styleId = styleId;
		this.value = value == null ? "" : value;
		this.onChange = onChange == null ? null : Handler(onChange);
		this.onSubmit = onSubmit == null ? null : Handler(onSubmit);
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
		var result = LayoutStyle();
		result.width = LayoutAxis.stretch();
		result.height = LayoutAxis.fixed(36.0);
		result.padding = Insets(10.0, 8.0, 10.0, 8.0);
		result.clipToParent = true;
		return result;
	}

	public function kind():StyleType
		return Kind;

	public function createState(context:BuildContext):TextInputState
		return TextInputState(value);

	public function updateState(state:TextInputState):Void
		state.adopt(value);

	public function body(context:BuildContext, state:TextInputState):ViewRoot {
		var id = context.rootId("text-input");
		var _ = state.version.value;

		var authored = enabled ? StyleState.empty() : StyleState.Disabled;
		var root = context.styledLocal(id, LayoutVisualKind.Box,
			StyleIdentity(TextField.Kind, styleId), style, authored);
		root.focusable = enabled;
		root.enabled = enabled;

		var focused = (context.interactionStates.read(id, StyleState.Focused).rawValue
			& StyleState.Focused.rawValue) != 0;
		var inherited = context.resolveStyle(Text.roleTarget(TextRole.Body), null);
		var resolvedTextStyle = textStyle != null ? textStyle : inherited.textStyle();
		var paragraph = inherited.paragraphStyle().withWrap(TextWrap.None);
		var fgColor = textColor != null ? textColor : inherited.getColor(StyleProperty.TextColor);
		var placeholderColor = context.theme.tokens.textSecondary;
		var accent = context.theme.tokens.accent;
		var selectionColor = Color.rgba(accent.red, accent.green, accent.blue, 0.25);

		var showPlaceholder = state.text.isEmpty() && placeholder != null && !placeholder.isEmpty();
		var shownText = showPlaceholder ? (placeholder == null ? "" : placeholder) : state.text;
		var paintColor = showPlaceholder ? placeholderColor : fgColor;

		var fonts = context.fonts;
		var textLayout:Null<TextLayout> = fonts != null
			? state.ensureLayout(fonts, shownText, resolvedTextStyle, paragraph, paintColor, showPlaceholder)
			: null;

		var viewportStyle = LayoutStyle();
		viewportStyle.width = LayoutAxis.stretch();
		viewportStyle.height = LayoutAxis.stretch();
		viewportStyle.clipToParent = true;
		viewportStyle.clipHorizontal = true;
		viewportStyle.clipVertical = true;
		var viewportNode = context.createNode(context.rootId("viewport"), LayoutVisualKind.Box, viewportStyle);
		viewportNode.hitTestSelf = false;

		var metrics = textLayout != null ? textLayout.measure() : null;
		var textHeight = metrics != null && metrics.height > 0.0 ? metrics.height : resolvedTextStyle.fontSize;
		var textY = state.contentHeight > textHeight ? (state.contentHeight - textHeight) * 0.5 : 0.0;

		var caretRect:Null<Rect> = null;
		if (focused && !showPlaceholder && textLayout != null) {
			var caret = textLayout.caret(TextPosition(state.caret, 0));
			var caretX = caret.x;
			if (state.contentWidth > 2.0) {
				if (caretX - state.scrollX > state.contentWidth - 2.0)
					state.scrollX = caretX - state.contentWidth + 2.0;
				else if (caretX - state.scrollX < 0.0)
					state.scrollX = caretX;
				if (state.scrollX < 0.0) state.scrollX = 0.0;
			}
			var caretTop = caret.y + caret.ascender.min(caret.descender);
			var caretHeight = (caret.descender - caret.ascender).abs();
			if (caretHeight <= 0.0) {
				caretTop = 0.0;
				caretHeight = textHeight;
			}
			caretRect = Rect(caretX - state.scrollX, textY + caretTop, 1.5, caretHeight);
		}

		if (focused && state.hasSelection() && !showPlaceholder && textLayout != null) {
			var rects = textLayout.selectionRects(TextPosition(state.selectionStart(), 0),
				TextPosition(state.selectionEnd(), 0));
			for (i in 0...rects.length) {
				var r = rects[i];
				if (r.width <= 0.0 || r.height <= 0.0) continue;
				var selStyle = LayoutStyle();
				selStyle.positioning = LayoutPositioning.Absolute;
				selStyle.positionX = r.x - state.scrollX;
				selStyle.positionY = textY + r.y;
				selStyle.width = LayoutAxis.fixed(r.width);
				selStyle.height = LayoutAxis.fixed(r.height);
				selStyle.background = selectionColor;
				var selNode = context.createNode(context.rootId("sel-" + i), LayoutVisualKind.Box, selStyle);
				selNode.hitTestSelf = false;
				viewportNode.add(selNode);
			}
		}

		if (!shownText.isEmpty()) {
			var textBoxStyle = LayoutStyle();
			textBoxStyle.positioning = LayoutPositioning.Absolute;
			textBoxStyle.positionX = -state.scrollX;
			textBoxStyle.positionY = textY;
			textBoxStyle.width = LayoutAxis.fit();
			textBoxStyle.height = LayoutAxis.fit();
			var textNode = context.createNode(context.rootId("text"), LayoutVisualKind.Text, textBoxStyle);
			textNode.text = shownText;
			textNode.textColor = paintColor;
			textNode.textStyle = resolvedTextStyle;
			textNode.paragraphStyle = paragraph;
			textNode.hitTestSelf = false;
			viewportNode.add(textNode);
		}

		if (caretRect != null && caretRect.width > 0.0 && caretRect.height > 0.0) {
			var caretStyle = LayoutStyle();
			caretStyle.positioning = LayoutPositioning.Absolute;
			caretStyle.positionX = caretRect.x;
			caretStyle.positionY = caretRect.y;
			caretStyle.width = LayoutAxis.fixed(caretRect.width);
			caretStyle.height = LayoutAxis.fixed(caretRect.height);
			caretStyle.background = accent;
			var caretNode = context.createNode(context.rootId("caret"), LayoutVisualKind.Box, caretStyle);
			caretNode.hitTestSelf = false;
			viewportNode.add(caretNode);
		}

		var capturedCaret = caretRect;
		viewportNode.onResolved((geometry:ResolvedLayoutItem) -> {
			var sizeChanged = state.contentWidth != geometry.width || state.contentHeight != geometry.height;
			state.contentOriginX = geometry.x;
			state.contentOriginY = geometry.y;
			state.contentWidth = geometry.width;
			state.contentHeight = geometry.height;
			var caret = capturedCaret;
			if (caret != null)
				context.textInput.publishCaret(id,
					Rect(geometry.x + caret.x, geometry.y + caret.y, caret.width, caret.height));
			if (sizeChanged && geometry.width > 0.0 && geometry.height > 0.0)
				state.bump();
		});
		root.add(viewportNode);

		var onChangeCb = onChange;
		var onSubmitCb = onSubmit;
		var isReadOnly = readOnly;
		var isEnabled = enabled;
		inline function emitChange(next:String):Void {
			var cb = onChangeCb;
			if (cb != null) cb.call(next);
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
			if (!isReadOnly) context.textInput.activate(id);
			state.bump();
		});
		var onBlur = (_:UiEvent) -> {
			state.dragging = false;
			context.textInput.deactivate(id);
			state.bump();
		};
		root.on(UiEventKind.Blur, onBlur);
		root.on(UiEventKind.FocusLost, onBlur);
		root.on(UiEventKind.PointerDown, event -> {
			if (!isEnabled || event.button != 0) return;
			context.requestFocus(id);
			if (!isReadOnly) context.textInput.activate(id);
			var offset = hitOffset(event.x);
			if (event.modifiers.contains(UiModifier.Shift)) state.caret = offset;
			else {
				state.anchor = offset;
				state.caret = offset;
			}
			state.dragging = true;
			state.bump();
			event.capturePointer();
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
								if (!isEnabled || isReadOnly || !context.textInput.isOwner(id)) return;
								var clean = TextInputState.stripLineBreaks(pasted);
								if (clean.isEmpty() && !state.hasSelection()) return;
								var next = state.replaceRange(state.selectionStart(), state.selectionEnd(), clean);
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
						if (cb != null) cb.call(state.text);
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

		root.semantics = Semantics(AccessibilityRole.TextField, label, state.text);
		return root;
	}
}
