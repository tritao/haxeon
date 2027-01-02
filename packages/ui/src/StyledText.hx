package haxeon.ui;

import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleIdentity;
import haxeon.ui.style.StyleType;
import std.text.StringBuilder;

/**
 * Text with spans styled apart from the rest (ADR 0048): the whole text as one `String`, and its spans. A string is
 * styled text with no spans, and converts to it without allocating, so a text view takes styled text alone.
 *
 * Build it by appending, so no code computes an offset: `StyledText.of("3 ").span(Text.StrongClass, "files").plain("
 * changed")`. A span takes its style from the cascade, as the type `StyleType.TextSpan` with its classes, under its
 * paragraph's style, and its local `TextStyleOverride` over that. Only text properties apply to it: its font, size,
 * weight, slant, letter spacing and color, and the lines and mark only a span draws. Spans are not nodes: they have no
 * box, and they nest only by classes. A link (`link`) and an icon (`icon`) are spans with a node laid over them.
 */
abstract StyledText(StyledTextValue) {
	/**
	 * `text` with `spans`, which must be sorted, disjoint, nonempty and within its code points. Prefer appending
	 * (`of`, `plain`, `span`), which needs no offsets.
	 */
	public function new(text:String, ?spans:Array<TextSpan>) {
		var value = text ?? "";
		var count = value.codePointCount();
		if (spans != null && spans.length > 0) {
			var previous = 0;
			for (span in spans) {
				if (span.start < previous || span.end <= span.start || span.end > count)
					throw Exception("Text spans must be sorted, disjoint, nonempty and within the text");
				previous = span.end;
			}
			this = StyledTextValue(value, StyledTextParts([value], spans.copy()), 1, spans.length, count);
		} else {
			this = StyledTextValue(value, null, 0, 0, count);
		}
	}

	/** A string as styled text with no spans. */
	@:from public static inline function fromString(text:String):StyledText
		return cast StyledTextValue(text ?? "", null, 0, 0, -1);

	/** Styled text that starts with `text`, unstyled; append to it with `plain` and `span`. */
	public static inline function of(text:String = ""):StyledText
		return fromString(text);

	/**
	 * `text` with a span of `className` over each of `ranges`, in code points: for marking ranges a search or a parse
	 * found. The ranges must be sorted, disjoint and nonempty.
	 */
	public static function marked(text:String, className:StyleClass, ranges:Array<{start:Int, end:Int}>):StyledText {
		if (ranges == null || ranges.length == 0) return fromString(text);
		var identity = TextSpan.identityOfClass(className);
		return StyledText(text, [for (range in ranges) TextSpan(range.start, range.end, identity, null, null, null,
			null)]);
	}

	/** The whole text, spans and all. */
	public var text:String {
		inline get return this.text();
	}

	/** The spans, sorted and disjoint; null for text with none. */
	public var spans:Null<Array<TextSpan>> {
		inline get return this.spans();
	}

	/** Whether the text has no spans. */
	public inline function isPlain():Bool
		return this.spanCount == 0;

	/** This text followed by `text`, unstyled. */
	public function plain(text:String):StyledText
		return append(text, null);

	/** This text followed by `text` as a span of `className`, with `style` over the class's style. */
	public function span(className:StyleClass, text:String, ?style:TextStyleOverride):StyledText
		return append(text, TextSpan.identityOfClass(className), style);

	/** This text followed by `text` as a span of every class of `classes`, with `style` over their style. */
	public function spanOf(classes:Array<StyleClass>, text:String, ?style:TextStyleOverride):StyledText
		return append(text, TextSpan.identityOf(classes), style);

	/** This text followed by `text` as a span of no class, styled by `style` alone. */
	public function styled(text:String, style:TextStyleOverride):StyledText
		return append(text, TextSpan.identityOfClass(null), style);

	/** The class of a link's span (`link`), re-exported as `Text.LinkClass`. */
	public static final LinkClass = StyleClass("link");

	/**
	 * This text followed by `text` as a link to `target`, a span of `LinkClass` with `style` over the class's style:
	 * activating it calls its `Text`'s `onLink` with `target`.
	 */
	public function link(text:String, target:String, ?style:TextStyleOverride):StyledText {
		if (target == null) throw Exception("A link needs a target");
		return append(text, TextSpan.identityOfClass(LinkClass), style, target);
	}

	/**
	 * This text followed by the icon `name`, inline: one character, U+FFFC, that the icon is drawn over, an em square
	 * in the paragraph's text size and color, or in `style`'s, centred on the text beside it. Assistive technology
	 * reads `label` in its place, and skips a decorative icon, one without a label.
	 */
	public function icon(name:IconName, ?label:String, ?style:TextStyleOverride):StyledText {
		if (name == null) throw Exception("An inline icon needs a name");
		return append(ObjectCharacter, TextSpan.identityOfClass(null), style, null, name, label);
	}

	/** The character an inline icon stands as in the text: U+FFFC, the object replacement character. */
	public static inline final ObjectCharacter = "\u{FFFC}";

	/**
	 * The text as assistive technology reads it: each inline icon's character replaced by its label, or dropped when it
	 * is decorative.
	 */
	public function spokenText():String {
		var text = this.text();
		var spans = this.spans();
		if (spans == null || !hasIcons()) return text;
		var buffer = StringBuilder();
		var at = text.startIndex(), point = 0;
		for (span in spans) {
			var icon = span.icon;
			if (icon == null) continue;
			var from = at;
			while (point < span.start) {
				at = text.indexAfter(at);
				point++;
			}
			buffer.append(text.slice(from, at));
			var label = span.label;
			if (label != null) buffer.append(label);
			at = text.indexAfter(at);
			point++;
		}
		buffer.append(text.slice(at, text.endIndex()));
		return buffer.toString();
	}

	/** The text `span`, one of its spans, covers. */
	public function spanText(span:TextSpan):String {
		var text = this.text();
		var at = text.startIndex(), point = 0;
		while (point < span.start) {
			at = text.indexAfter(at);
			point++;
		}
		var from = at;
		while (point < span.end) {
			at = text.indexAfter(at);
			point++;
		}
		return text.slice(from, at);
	}

	/** Whether any span is a link. */
	public function hasLinks():Bool {
		var spans = this.spans();
		if (spans != null) {
			for (span in spans) {
				if (span.link != null) return true;
			}
		}
		return false;
	}

	/** Whether any span is an inline icon. */
	public function hasIcons():Bool {
		var spans = this.spans();
		if (spans != null) {
			for (span in spans) {
				if (span.icon != null) return true;
			}
		}
		return false;
	}

	/** Whether `other` is the same text with the same spans. */
	public inline function equals(other:StyledText):Bool
		return this == (cast other:StyledTextValue);

	/* `text` appended, as a span of `identity` unless that is null, without copying what came before (`StyledTextParts`). */
	function append(text:String, identity:Null<StyleIdentity>, ?style:TextStyleOverride, ?link:String, ?icon:IconName,
			?label:String):StyledText {
		if (text == null || text.isEmpty()) return cast this;
		var start = this.count >= 0 ? this.count : this.text().codePointCount();
		var end = start + text.codePointCount();
		var current = this.parts;
		var parts = current == null ? StyledTextParts([this.head], []) : current.extending(this.pieceCount,
			this.spanCount);
		parts.pieces.push(text);
		if (identity != null) parts.spans.push(TextSpan(start, end, identity, style, link, icon, label));
		return cast StyledTextValue("", parts, this.pieceCount == 0 ? 2 : this.pieceCount + 1,
			identity == null ? this.spanCount : this.spanCount + 1, end);
	}
}

/**
 * What styled text holds: its text, a string, until something is appended to it; then the first `pieceCount` pieces
 * and `spanCount` spans of parts that text appended to it later may share and grow past. And its code point count,
 * -1 until counted.
 */
@:allow(haxeon.ui.StyledText)
struct StyledTextValue implements Equatable {
	function new(final head:String, final parts:Null<StyledTextParts>, final pieceCount:Int, final spanCount:Int,
			final count:Int) {}

	function text():String {
		var shared = parts;
		return shared == null ? head : shared.textOf(pieceCount);
	}

	function spans():Null<Array<TextSpan>> {
		var shared = parts;
		return shared == null || spanCount == 0 ? null : shared.spansOf(spanCount);
	}

	/** Whether `other` holds the same text with the same spans, however each was built. */
	public function equals(other:StyledTextValue):Bool {
		if (spanCount != other.spanCount || text() != other.text()) return false;
		if (spanCount == 0) return true;
		var mine = parts, theirs = other.parts;
		if (mine == null || theirs == null) return false;
		for (index in 0...spanCount) {
			if (mine.spans[index] != theirs.spans[index]) return false;
		}
		return true;
	}
}

/**
 * The pieces and spans of styled text built by appending, shared by every text of one chain: the newest text pushes
 * onto them, and text appended to again after something else was (a branch) copies its own first. So building by
 * appending is linear, in a loop as in a chain, and the text is joined once, when it is first read.
 */
private class StyledTextParts {
	/* The first `joinedCount` pieces, joined. */
	var joined:String = "";
	var joinedCount = 0;

	public function new(public final pieces:Array<String>, public final spans:Array<TextSpan>) {}

	/** Parts to append to text of the first `pieceCount` pieces and `spanCount` spans: these, unless it is a branch. */
	public function extending(pieceCount:Int, spanCount:Int):StyledTextParts
		return pieceCount == pieces.length && spanCount == spans.length
			? this
			: StyledTextParts(pieces.slice(0, pieceCount), spans.slice(0, spanCount));

	/** The first `count` pieces joined; the newest text's is kept, and extended when more is appended. */
	public function textOf(count:Int):String {
		if (count == joinedCount) return joined;
		if (count < joinedCount || count < pieces.length) return pieces.slice(0, count).join("");
		var buffer = StringBuilder();
		buffer.append(joined);
		for (index in joinedCount...count) buffer.append(pieces[index]);
		joined = buffer.toString();
		joinedCount = count;
		return joined;
	}

	/** The first `count` spans: the array itself when no text appended past them. */
	public function spansOf(count:Int):Array<TextSpan>
		return count == spans.length ? spans : spans.slice(0, count);
}

/**
 * A span of styled text: a range of its code points, the style identity it resolves as (`StyleType.TextSpan` with its
 * classes), and a local style over what its classes give it.
 */
struct TextSpan implements Equatable {
	/** Its first code point. */
	public final start:Int;
	/** The code point after its last. */
	public final end:Int;
	/** What its rules select on: `StyleType.TextSpan` with its classes, one shared identity per list of classes. */
	public final identity:StyleIdentity;
	/** Changes to the style its classes give it. */
	public final style:Null<TextStyleOverride>;
	/** For a link, what it links to, which its paragraph's `Text.onLink` is called with; null for any other span. */
	public final link:Null<String>;
	/** For an inline icon, which icon it shows over its one character; null for any other span. */
	public final icon:Null<IconName>;
	/** For an inline icon, what assistive technology reads in its place; null for a decorative one. */
	public final label:Null<String>;

	@:allow(haxeon.ui.StyledText)
	function new(start:Int, end:Int, identity:StyleIdentity, style:Null<TextStyleOverride>, link:Null<String>,
			icon:Null<IconName>, label:Null<String>) {
		this.start = start;
		this.end = end;
		this.identity = identity;
		this.style = style;
		this.link = link;
		this.icon = icon;
		this.label = label;
	}

	/** Whether `other` covers the same range with the same classes, style, link and icon. */
	public function equals(other:TextSpan):Bool
		return start == other.start && end == other.end && identity.classes == other.identity.classes
			&& style == other.style && link == other.link && icon == other.icon && label == other.label;

	static final identities:Map<String, StyleIdentity> = [];

	/**
	 * The one identity of spans of `classes`, keyed by their names, so spans of the same classes share it and a span
	 * costs one resolver lookup.
	 */
	@:allow(haxeon.ui.StyledText)
	static function identityOf(classes:Null<Array<StyleClass>>):StyleIdentity {
		if (classes == null || classes.length == 0) return identityOfClass(null);
		if (classes.length == 1) return identityOfClass(classes[0]);
		var key = [for (name in classes) name.name].join(" ");
		var known = identities.get(key);
		if (known != null) return known;
		var made = StyleIdentity(StyleType.TextSpan, null, classes);
		identities.set(key, made);
		return made;
	}

	/** `identityOf` for one class, or none: allocates only the first time it sees the class. */
	@:allow(haxeon.ui.StyledText)
	static function identityOfClass(className:Null<StyleClass>):StyleIdentity {
		var key = className == null ? "" : className.name;
		var known = identities.get(key);
		if (known != null) return known;
		var made = StyleIdentity(StyleType.TextSpan, null, className == null ? null : [className]);
		identities.set(key, made);
		return made;
	}
}
