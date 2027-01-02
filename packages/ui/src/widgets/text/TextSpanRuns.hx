package haxeon.ui.widgets.text;

import haxeon.ui.Color;
import haxeon.ui.StyledText;
import haxeon.ui.TextRuns;
import haxeon.ui.TextStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.LiveTextBinding.TextSpanResolver;
import haxeon.ui.core.RenderNode;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.TextCodes;

/**
 * The runs of a paragraph's styled text (ADR 0048): each span resolved as its identity under the paragraph's style,
 * then its shaping runs and paint runs. A span takes the paragraph's text style, local changes included, wherever its
 * own rules leave the paragraph's computed value as it is, and its local style over both. Text no span shapes apart
 * makes no shaping runs, and text no span paints apart no paint runs, so plain text has no runs at all. An inline icon's
 * span shapes as an object an em square in its text size, and keeps its color, in `iconColors`, for its icon to paint.
 */
internal final class TextSpanRuns implements TextSpanResolver {
	final resolved:Array<ResolvedSpan> = [];

	/** The color of each inline icon of the text `runs` last made runs of, in order. */
	public final iconColors:Array<Color> = [];

	/**
	 * Runs for spans of a paragraph `context` resolved as `paragraph`, which shapes its text with `base` and paints it
	 * with `baseColor`.
	 */
	public function new(final context:BuildContext, final paragraph:ComputedStyle, final base:TextStyle,
			final baseColor:Color) {}

	/** Resolves the runs of `value` with no link nodes (`TextSpanResolver`). */
	public function resolveRuns(value:StyledText):Null<TextRuns>
		return runs(value);

	/**
	 * The runs of `value`; null when no span shapes or paints its text apart from the paragraph. `links` are the nodes of
	 * its links in order, whose states their spans take.
	 */
	public function runs(value:StyledText, ?links:Array<RenderNode>):Null<TextRuns> {
		var spans = value.spans;
		if (spans == null) return null;
		var shaping:Array<TextShapingRun> = [];
		var paint:Array<TextPaintRun> = [];
		var shapedApart = false, at = 0, link = 0;
		iconColors.truncate(0);
		for (span in spans) {
			appendShaping(shaping, at, span.start, base);
			var states = StyleState.empty();
			if (span.link != null && links != null) states = context.spanStates(links[link++].id, span.identity);
			var resolved = resolve(span.identity, states);
			var local = span.style;
			var style = local == null ? resolved.text : local.applyText(resolved.text, context.rootSize());
			var color = local != null && local.color != null ? local.color : resolved.color;
			if (span.icon != null) {
				// An icon draws itself in its span's color; the character it stands as paints nothing.
				shaping.push(TextShapingRun(span.start, span.end, style, style.fontSize, style.fontSize));
				iconColors.push(color);
				shapedApart = true;
				at = span.end;
				continue;
			}
			if (style != base) shapedApart = true;
			appendShaping(shaping, span.start, span.end, style);
			var painted = color == resolved.color ? resolved.paint : resolved.paintWith(color, baseColor);
			if (painted != null) appendPaint(paint, span.start, span.end, painted);
			at = span.end;
		}
		appendShaping(shaping, at, value.text.codePointCount(), base);
		if (!shapedApart && paint.length == 0) return null;
		return TextRuns(shapedApart ? shaping : null, paint);
	}

	function resolve(identity:StyleIdentity, states:StyleState):ResolvedSpan {
		for (known in resolved) {
			if (known.classes == identity.classes && known.states == states) return known;
		}
		var computed = context.resolveSpan(paragraph, identity, states);
		var made = ResolvedSpan(identity.classes, states, inherit(computed), colorOf(computed),
			TextCodes.decorationLineOf(computed.getInteger(StyleProperty.TextDecorationLine)),
			visible(computed.getColor(StyleProperty.TextDecorationColor)),
			visible(computed.getColor(StyleProperty.TextMark)),
			baseColor);
		resolved.push(made);
		return made;
	}

	/* The span's text style: its own rules' values where they change the paragraph's, the paragraph's text otherwise. */
	function inherit(computed:ComputedStyle):TextStyle {
		var own = computed.textStyle(), parent = paragraph.textStyle();
		return TextStyle(own.fontSize != parent.fontSize ? own.fontSize : base.fontSize,
			own.font != parent.font ? own.font : base.font,
			own.letterSpacing != parent.letterSpacing ? own.letterSpacing : base.letterSpacing,
			own.fontWeight != parent.fontWeight ? own.fontWeight : base.fontWeight,
			own.fontStyle != parent.fontStyle ? own.fontStyle : base.fontStyle);
	}

	function colorOf(computed:ComputedStyle):Color {
		var own = computed.getColor(StyleProperty.TextColor);
		return own != paragraph.getColor(StyleProperty.TextColor) ? own : baseColor;
	}

	static inline function visible(color:Color):Null<Color>
		return color.alpha > 0.0 ? color : null;

	static function appendShaping(runs:Array<TextShapingRun>, start:Int, end:Int, style:TextStyle):Void {
		if (end <= start) return;
		var last = runs.length == 0 ? null : runs[runs.length - 1];
		if (last != null && !last.isObject() && last.end == start && last.style == style) {
			runs[runs.length - 1] =
				last.withRange(last.start, end);
		}
		else {
			runs.push(TextShapingRun(start, end, style));
		}
	}

	static function appendPaint(runs:Array<TextPaintRun>, start:Int, end:Int, paint:TextPaint):Void {
		var last = runs.length == 0 ? null : runs[runs.length - 1];
		if (last != null && last.end == start
			&& last.paint.same(paint)) {
			runs[runs.length - 1] = last.withRange(last.start, end);
		}
		else {
			runs.push(TextPaintRun(start, end, paint));
		}
	}
}

/** What a span's classes, in its states, give it under one paragraph: its text style, color, lines and mark, and the paint they make. */
private final class ResolvedSpan {
	/** How it paints in its own color; null when it paints as the paragraph does. */
	public final paint:Null<TextPaint>;

	public function new(public final classes:Array<String>, public final states:StyleState, public final text:TextStyle,
			public final color:Color, public final decoration:TextDecorationLine,
			public final decorationColor:Null<Color>, public final mark:Null<Color>, baseColor:Color) {
		paint = paintWith(color, baseColor);
	}

	/** How it paints in `color` over a paragraph painted in `baseColor`; null when that is as the paragraph paints. */
	public function paintWith(color:Color, baseColor:Color):Null<TextPaint> {
		var recolored = color != baseColor;
		if (!recolored && decoration.bits == 0 && mark == null) return null;
		return TextPaint(recolored ? color : null, decoration, decorationColor, mark);
	}
}
