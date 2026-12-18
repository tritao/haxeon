package haxeon.ui.widgets.text;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.*;
import haxeon.ui.core.*;
import haxeon.ui.theme.TextRole;
import std.text.TextCursor;

/** Search marking without splitting text runs or changing their wrapping. */
class HighlightedText implements Stateful<HighlightedTextState> {
	/** The kind of component it is, "highlighted-text". */
	public static final Kind = new StyleType("highlighted-text");

	final value:String;
	final query:String;
	final style:Null<LayoutStyle>;
	final color:Null<Color>;
	final textStyle:Null<TextStyleOverride>;
	final role:Null<TextRole>;

	/** Text showing `value` with every match of `query` marked. */
	public function new(value:String, query:String, ?style:LayoutStyle, ?color:Color,
			?textStyle:TextStyleOverride, ?role:TextRole) {
		this.value = value;
		this.query = query;
		this.style = style;
		this.color = color;
		this.textStyle = textStyle;
		this.role = role;
	}

	/** The ranges, in code points as native text ranges are, where a word of `query` occurs in `value`, ignoring case. */
	public static function matches(value:String, query:String):Array<{start:Int, end:Int}> {
		var result:Array<{start:Int, end:Int}> = [];
		var lower = value.toLowerCase();
		for (term in splitWhitespace(query.trim().toLowerCase())) {
			if (term.isEmpty()) continue;
			var length = term.codePointCount();
			var cursor = new TextCursor(lower), point = 0;
			while (true) {
				var found = lower.find(term, cursor.index());
				if (found == null) break;
				point += lower.slice(cursor.index(), found).codePointCount();
				result.push({start: point, end: point + length});
				cursor = new TextCursor(lower, found);
				cursor.skipText(term);
				point += length;
			}
		}
		result.sort((a, b) -> a.start - b.start);
		var merged:Array<{start:Int, end:Int}> = [];
		for (range in result) {
			var previous = merged.length == 0 ? null : merged[merged.length - 1];
			if (previous != null
				&& range.start <= previous.end) previous.end = previous.end.max(range.end);
			else merged.push(range);
		}
		return merged;
	}

	static function splitWhitespace(text:String):Array<String> {
		var parts:Array<String> = [];
		var cursor = new TextCursor(text);
		while (!cursor.atEnd()) {
			cursor.skipWhile(isWhitespace);
			if (cursor.atEnd()) break;
			var start = cursor.index();
			cursor.skipWhile(code -> !isWhitespace(code));
			parts.push(cursor.sliceFrom(start));
		}
		return parts;
	}

	static inline function isWhitespace(code:Int):Bool
		return code == 32 || code == 9 || code == 10 || code == 13 || code == 11 || code == 12;

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is HighlightedText)) return false;
		var other:HighlightedText = cast previous;
		return value == other.value && query == other.query && color == other.color && textStyle == other.textStyle
			&& role == other.role
			&& (style == null
			|| other.style == null ? style == other.style : haxeon.Diff.mask(style, other.style) == 0);
	}

	public function createState(context:BuildContext):HighlightedTextState
		return new HighlightedTextState();

	public function body(context:BuildContext, state:HighlightedTextState):ViewRoot {
		var node = new Text(value, style, color, textStyle, role).makeNode(context);
		var ranges = matches(value, query);
		var fonts = context.fonts;
		if (ranges.length == 0 || fonts == null) return node;
		var text = node.textStyle, paragraph = node.paragraphStyle;
		var foreground = node.textColor, accent = context.theme.tokens.accent;
		var resource = state.layout(fonts);
		resource.update(value, text, paragraph, foreground,
			Color.rgba(accent.red, accent.green, accent.blue, 0.20), ranges, query);
		node.visualKind = LayoutVisualKind.Custom;
		node.intrinsicContent = resource.content;
		return node;
	}
}

/** A highlighted text's state while it is mounted: the layout it draws its marked text with, once it has a match. */
class HighlightedTextState implements Disposable {
	var made:Null<SearchTextLayout> = null;

	internal function new() {}

	/** The layout, made with `fonts` when first asked for. */
	internal function layout(fonts:FontCollection):SearchTextLayout {
		var current = made;
		if (current != null) return current;
		var layout = new SearchTextLayout(fonts);
		made = layout;
		return layout;
	}

	public function dispose():Void {
		var current = made;
		if (current != null) current.dispose();
		made = null;
	}
}

internal class SearchTextLayout implements Disposable {
	public final content:LayoutRenderableContent;
	final layout:TextLayout;
	final measurement:LayoutMeasuredContent;
	var value:String = "";
	var text:TextStyle;
	var paragraph:ParagraphStyle;
	var highlight:Color = Color.rgba(0, 0, 0, 0);
	var ranges:Array<{start:Int, end:Int}> = [];
	var query:String = "";
	var foreground:Color = Color.rgba(0, 0, 0, 0);
	public function new(fonts:FontCollection) {
		text = new TextStyle();
		paragraph = new ParagraphStyle();
		layout = TextLayout.create(fonts, "", 100000, text, paragraph);
		measurement = new LayoutMeasuredContent(constraints -> {
			var width = constraints.maxWidth.clamp(1, 100000);
			if (layout.width != width) layout.update(value, width, text, paragraph);
			var size = layout.measure();
			return new LayoutMeasureResult(width.min(size.width), size.height);
		});
		content = new LayoutRenderableContent(measurement, (canvas, _) -> {
			for (range in ranges) for (rect in layout.selectionRects(new TextPosition(range.start, 0),
				new TextPosition(range.end, 0)))
				canvas.fillRectIfPositive(rect, highlight);
			canvas.drawText(layout, 0, 0);
		});
	}
	public function update(value:String, text:TextStyle, paragraph:ParagraphStyle, foreground:Color,
			highlight:Color, ranges:Array<{
				start:Int,
				end:Int
			}>, query:String):Void {
		// The ranges follow from the value and the query.
		if (value == this.value && query == this.query && text == this.text && paragraph == this.paragraph
			&& foreground == this.foreground && highlight == this.highlight) return;
		this.query = query;
		this.foreground = foreground;
		this.value = value;
		this.text = text;
		this.paragraph = paragraph;
		this.highlight = highlight;
		this.ranges = ranges;
		layout.update(value, layout.width, text, paragraph);
		layout.setColor(foreground);
		measurement.invalidate();
		content.invalidatePaint();
	}
	public function dispose():Void {
		content.dispose();
		layout.dispose();
	}
}
