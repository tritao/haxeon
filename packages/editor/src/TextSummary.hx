package haxeon.editor;

/**
 * Flat value-type summary of a rope chunk or subtree.
 *
 * Combining two adjacent summaries is associative, so a `SumTree` can seek
 * bytes, code points, UTF-16 units, or line breaks in O(log n) with zero heap
 * allocations per summary. Lines are separated by U+000A (`\n`); line lengths
 * count Unicode code points.
 */
struct TextSummary implements Equatable {
	/** Identity element for summary combination. */
	public static final zero:TextSummary = TextSummary(0, 0, 0, 0, 0, 0, 0);

	/** Number of UTF-8 bytes. */
	public final bytes:Int;

	/** Number of Unicode scalar values (code points). */
	public final codepoints:Int;

	/** Number of UTF-16 code units. */
	public final utf16:Int;

	/** Number of U+000A line-feed characters. */
	public final newlines:Int;

	/** Code points before the first newline, or all of them when there is none. */
	public final firstLine:Int;

	/** Code points after the last newline, or all of them when there is none. */
	public final lastLine:Int;

	/** Longest line length in code points within this span. */
	public final longestLine:Int;

	/** Creates a text summary. */
	public function new(bytes:Int, codepoints:Int, utf16:Int, newlines:Int, firstLine:Int,
			lastLine:Int, longestLine:Int) {
		this.bytes = bytes;
		this.codepoints = codepoints;
		this.utf16 = utf16;
		this.newlines = newlines;
		this.firstLine = firstLine;
		this.lastLine = lastLine;
		this.longestLine = longestLine;
	}

	/** Combines this summary with an adjacent following summary `other`. */
	public function add(other:TextSummary):TextSummary {
		var joined = lastLine + other.firstLine;
		var longest = longestLine > other.longestLine ? longestLine : other.longestLine;
		return TextSummary(bytes + other.bytes, codepoints + other.codepoints, utf16 + other.utf16,
			newlines + other.newlines, newlines == 0 ? joined : firstLine,
			other.newlines == 0 ? joined : other.lastLine, joined > longest ? joined : longest);
	}

	/** Associative binary combiner for `SumTree`. */
	public static function combine(left:TextSummary, right:TextSummary):TextSummary
		return left.add(right);

	/** Projection onto code points for `SumTree.seek`. */
	public static function codepointsOf(summary:TextSummary):Float
		return summary.codepoints;

	/** Projection onto UTF-8 bytes for `SumTree.seek`. */
	public static function bytesOf(summary:TextSummary):Float
		return summary.bytes;

	/** Projection onto UTF-16 code units for `SumTree.seek`. */
	public static function utf16Of(summary:TextSummary):Float
		return summary.utf16;

	/** Projection onto line breaks for `SumTree.seek`. */
	public static function newlinesOf(summary:TextSummary):Float
		return summary.newlines;
}
