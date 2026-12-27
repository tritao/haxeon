package haxeon.ui.widgets.text;

import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

import haxeon.ui.Color;
import haxeon.ui.LayoutStyle;
import haxeon.ui.StyledText;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.theme.TextRole;
import std.text.TextCursor;

/**
 * Text with every match of a search marked: styled text whose matches are spans of `Text.MarkClass`, so marking
 * neither splits the text's shaping nor changes its wrapping, and the theme's mark rule gives the matches their look.
 */
struct HighlightedText implements Component implements Equatable {
	/** The kind of component it is, "highlighted-text". */
	public static final Kind = StyleType("highlighted-text");

	final style:Null<LayoutStyle>;
	final color:Null<Color>;
	final textStyle:Null<TextStyleOverride>;
	final role:Null<TextRole>;

	/** Text showing `value` with every match of `query` marked. */
	public function new(final value:String, final query:String, ?style:LayoutStyle, ?color:Color,
			?textStyle:TextStyleOverride, ?role:TextRole) {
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
			var cursor = TextCursor(lower), point = 0;
			while (true) {
				var found = lower.find(term, cursor.index());
				if (found == null) break;
				point += lower.slice(cursor.index(), found).codePointCount();
				result.push({start: point, end: point + length});
				cursor = TextCursor(lower, found);
				cursor.skipText(term);
				point += length;
			}
		}
		result.sort((a, b) -> std.Comparison.compare(a.start, b.start));
		var merged:Array<{start:Int, end:Int}> = [];
		for (range in result) {
			var previous = merged.length == 0 ? null : merged[merged.length - 1];
			if (previous != null
				&& range.start <= previous.end) {
				previous.end = previous.end.max(range.end);
			}
			else {
				merged.push(range);
			}
		}
		return merged;
	}

	static function splitWhitespace(text:String):Array<String> {
		var parts:Array<String> = [];
		var cursor = TextCursor(text);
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

	public function body(context:BuildContext):ViewRoot
		return Text(StyledText.marked(value, Text.MarkClass, matches(value, query)), style, color, textStyle, role)
			.makeNode(context);
}
