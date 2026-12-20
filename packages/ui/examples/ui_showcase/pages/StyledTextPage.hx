package pages;

import UiExplorer;
import haxeon.ui.Color;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.StyledText;
import haxeon.ui.TextStyle;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleValue;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.HighlightedText;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;

/**
 * Styled text (ADR 0048): paragraphs whose spans take their style from the theme's span classes and the application's
 * own span rules, links and inline icons within a paragraph, a search highlight, and a long paragraph of mixed runs, the page's
 * render-cost scene.
 */
class StyledTextPage {
	/** The showcase's own span class: removed text, struck through in a muted color. */
	static final RemovedClass = StyleClass("removed");

	/** The showcase's own span class: a keyboard key, in the monospace font on a mark of its own. */
	static final KeyClass = StyleClass("key");

	/** Gives the showcase's span classes their style. */
	public static function installStyles(explorer:UiExplorer):Void {
		var sheet = explorer.context.buildContext.styleSheet;
		sheet.rule(StyleSelector.widget(Text.SpanKind).className(RemovedClass), [
			StyleValue.textDecorationLine(TextDecorationLine.Strikethrough),
			StyleValue.color(StyleProperty.TextDecorationColor, Color.rgba(0.88, 0.30, 0.30, 1.0))
		]);
		sheet.rule(StyleSelector.widget(Text.SpanKind).className(KeyClass), [
			StyleValue.font(FontFamily.Monospace),
			StyleValue.fontWeight(FontWeight.SemiBold),
			StyleValue.color(StyleProperty.TextMark, Color.rgba(0.45, 0.55, 0.75, 0.28))
		]);
	}

	public static function build(explorer:UiExplorer, items:Array<Keyed>):Void {
		explorer.pageHeading(items, "Styled Text",
			"Spans of one paragraph styled by class: they wrap, truncate and measure with the text around them.");

		items.push(explorer.keyed("styled-inline", explorer.panel("styled-inline-card", [
			explorer.keyed("heading", explorer.heading("Theme span classes")),
			explorer.keyed("strong", paragraph(StyledText.of("Changes are ").span(Text.StrongClass, "saved")
				.plain(" as you type, and ").span(Text.EmphasisClass, "undo").plain(" goes back one edit at a time."))),
			explorer.keyed("code", paragraph(StyledText.of("Call ").span(Text.CodeClass, "layout.measure()")
				.plain(" before ").span(Text.CodeClass, "paint()").plain(", or read the size from ")
				.span(Text.CodeClass, "node.frame").plain("."))),
			explorer.keyed("link", Text(StyledText.of("Read the ").link("style guide", "style guide")
				.plain(" or the ").link("release notes",
				"release notes").plain(" for what changed: point at a link, press it or Tab to it."),
				paragraphStyle(), null, null, null, target -> explorer.state.styledLastLink = 'Followed: $target')),
			explorer.keyed("followed", explorer.caption(explorer.state.styledLastLink)),
			explorer.keyed("local", paragraph(StyledText.of("A span can change its own style: ")
				.styled("larger", TextStyleOverride.text(Length.rem(1.375))).plain(", ")
				.styled("tinted", TextStyleOverride.foreground(Color.rgba(0.20, 0.70, 0.55, 1.0)))
				.plain(" or ").spanOf([Text.StrongClass, Text.EmphasisClass], "both bold and italic").plain(".")))
		])));

		items.push(explorer.keyed("styled-rules", Row([
			explorer.keyed("application", explorer.panel("styled-application-card", [
				explorer.keyed("heading", explorer.heading("Application span rules")),
				explorer.keyed("removed", paragraph(StyledText.of("Price: ").span(RemovedClass, "$40").plain(" $32"))),
				explorer.keyed("keys", paragraph(StyledText.of("Press ").span(KeyClass, "Ctrl").plain(" + ")
					.span(KeyClass, "K").plain(" to search, ").span(KeyClass, "Esc").plain(" to close."))),
				explorer.keyed("icons", Text(StyledText.of("Icons sit in the line: ")
					.icon(IconName.Search, "search", TextStyleOverride.foreground(Color.rgba(0.30, 0.55, 0.95, 1.0)))
					.plain(" finds, ")
					.icon(IconName.Plus, "add", TextStyleOverride.foreground(Color.rgba(0.20, 0.70, 0.55, 1.0)))
					.plain(" adds, a larger ")
					.icon(IconName.Close, "close",
					new TextStyleOverride(null, Length.rem(1.875), null, null, null, null, null, null, null,
					Color.rgba(0.88, 0.30, 0.30, 1.0)))
					.plain(" closes, and ").icon(IconName.ChevronRight).link("one leads on", "icons"),
					paragraphStyle(), null, TextStyleOverride.text(Length.rem(1.25)), null,
					target -> explorer.state.styledLastLink = 'Followed: $target'))
			])),
			explorer.keyed("search", explorer.panel("styled-search-card", [
				explorer.keyed("heading", explorer.heading("Search highlight")),
				explorer.keyed("query", explorer.caption("Matches of \"text\"")),
				explorer.keyed("found", HighlightedText("Styled text marks every match of a search in its text.",
					"text", paragraphStyle())),
				explorer.keyed("truncated", truncatedLine(explorer))
			]))
		], explorer.rowStyle(14.0))));

		var measuring = explorer.state.styledMeasureFrame;
		items.push(explorer.keyed("styled-runs", explorer.panel("styled-runs-card", [
			explorer.keyed("heading", explorer.heading("Mixed runs")),
			explorer.keyed("paragraph", measuring < 0
				? Text(mixedRunsProse(), paragraphStyle(), null, null, null,
				target -> explorer.state.styledLastLink = 'Followed: $target')
				: paragraph(mixedRuns(400, measuring)))
		])));
	}

	/** Readable prose exercising multiple inline span classes, sizes, tints, and links within a single paragraph. */
	static function mixedRunsProse():StyledText {
		return StyledText.of("A single ")
			.span(Text.StrongClass, "StyledText")
			.plain(" paragraph splits into shaping runs only at ")
			.span(Text.EmphasisClass, "style and bidi boundaries")
			.plain(", so ")
			.span(Text.CodeClass, "measure()")
			.plain(" and ")
			.span(Text.CodeClass, "paint()")
			.plain(" share one cached line layout. Inline overrides like ")
			.styled("larger type", TextStyleOverride.text(Length.rem(1.1875)))
			.plain(" or ")
			.styled("semantic accents", TextStyleOverride.foreground(Color.rgba(0.18, 0.56, 0.86, 1.0)))
			.plain(" align cleanly on the same baseline alongside interactive ")
			.link("span links", "mixed-runs")
			.plain(" and keyboard hints such as ")
			.span(KeyClass, "Tab")
			.plain(", without allocating separate widget nodes per word.");
	}

	/**
	 * A paragraph of `count` words, each in one of a cycle of sizes, weights, slants and paints, the cycle starting
	 * `shift` words in.
	 */
	public static function mixedRuns(count:Int, shift:Int):StyledText {
		var words = [
			"shaping",
			"runs",
			"split",
			"at",
			"style",
			"and",
			"bidi",
			"boundaries",
			"while",
			"paint",
			"never",
			"lays",
			"out"
		];
		var text = StyledText.of();
		for (index in 0...count) {
			var word = words[index % words.length] + " ";
			text = switch (index + shift) % 6 {
				case 0: text.plain(word);
				case 1: text.span(Text.StrongClass, word);
				case 2: text.styled(word, TextStyleOverride.text(Length.rem(0.8125 + (index + shift) % 4 * 0.1875)));
				case 3: text.span(Text.EmphasisClass, word);
				case 4: text.span(Text.CodeClass, word);
				case _: text.span(Text.LinkClass, word);
			};
		}
		return text;
	}

	/** A line too long for its 300 px, cut at its end with an ellipsis that keeps the spans' styles before it. */
	static function truncatedLine(explorer:UiExplorer):Column {
		var line = StyledText.of("A line that ").span(Text.StrongClass, "truncates")
			.plain(" keeps each span's style up to the ellipsis, ").span(Text.CodeClass, "code").plain(" included.");
		return Column([explorer.keyed("line", MiddleEllipsisText(line, false))],
			LayoutStyle {width = LayoutAxis.fixed(300.0)});
	}

	static function paragraph(value:StyledText):Text
		return Text(value, paragraphStyle());

	static function paragraphStyle():LayoutStyle
		return LayoutStyle {width = LayoutAxis.grow()};
}
