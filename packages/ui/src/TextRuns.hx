package haxeon.ui;

import haxeon.ui.TextStyle;

/**
 * The runs of a text node's text (ADR 0048), in code points: its shaping runs, which cover the text in order, and its
 * paint runs, sorted and disjoint. Without shaping runs the node's text style shapes all of its text, and without paint
 * runs its text color paints all of it; a node of plain text has no runs at all. Runs are immutable and compared by
 * value, so a node given equal runs changes nothing, and runs that differ only in paint lay nothing out again.
 */
final class TextRuns {
	/** What the text is shaped with, range by range; empty when the node's text style shapes all of it. */
	public final shaping:Array<TextShapingRun>;
	/** What is painted over the shaped glyphs; empty when the node's text color paints all of them. */
	public final paint:Array<TextPaintRun>;

	/**
	 * Runs of a text: `shaping` covering it in order (an empty text takes one run from 0 to 0), and `paint` sorted and
	 * disjoint. That the shaping runs end where the text does is checked when the node is laid out.
	 */
	public function new(?shaping:Array<TextShapingRun>, ?paint:Array<TextPaintRun>) {
		this.shaping = shaping == null ? [] : shaping.copy();
		this.paint = paint == null ? [] : paint.copy();
		var next = 0;
		for (run in this.shaping) {
			if (run.start != next || (run.end == run.start && this.shaping.length != 1))
				throw Exception("Text shaping runs must cover the text in order");
			next = run.end;
		}
		var previous = 0;
		for (run in this.paint) {
			if (run.start < previous) throw Exception("Text paint runs must be sorted and disjoint");
			previous = run.end;
		}
	}

	/** Where the shaping runs end, which is where the text must; -1 without shaping runs. */
	public function shapingEnd():Int
		return shaping.length == 0 ? -1 : shaping[shaping.length - 1].end;

	/** Whether a shaping run shapes its range with another style than `base`, or is an inline object. */
	public function shapesApartFrom(base:TextStyle):Bool {
		for (run in shaping) {
			if (run.style != base || run.isObject()) return true;
		}
		return false;
	}

	/** Whether `left` and `right` shape a text alike: the same runs, or none. */
	public static function sameShaping(left:Null<TextRuns>, right:Null<TextRuns>):Bool {
		if (left == right) return true;
		var a = left == null ? NoShaping : left.shaping, b = right == null ? NoShaping : right.shaping;
		if (a.length != b.length) return false;
		for (index in 0...a.length) {
			if (!a[index].same(b[index])) return false;
		}
		return true;
	}

	/** Whether `left` and `right` paint a text alike: the same runs, or none. */
	public static function samePaint(left:Null<TextRuns>, right:Null<TextRuns>):Bool {
		if (left == right) return true;
		var a = left == null ? NoPaint : left.paint, b = right == null ? NoPaint : right.paint;
		if (a.length != b.length) return false;
		for (index in 0...a.length) {
			var x = a[index], y = b[index];
			if (x.start != y.start || x.end != y.end || !x.samePaint(y)) return false;
		}
		return true;
	}

	/** Whether `left` and `right` are equal runs: both null, or alike in shaping and paint. */
	public static function same(left:Null<TextRuns>, right:Null<TextRuns>):Bool
		return left == right || (left != null && right != null && sameShaping(left, right) && samePaint(left, right));

	/** A hash of the runs, equal for equal runs. */
	public function fingerprint():Int {
		var hash = shaping.length * 31 + paint.length;
		for (run in shaping) {
			hash = hash * 31 + run.start * 7 + run.end + std.Hashing.hash(run.style) + std.Hashing.hash(run.objectWidth)
				* 3
				+ std.Hashing.hash(run.objectHeight);
		}
		for (run in paint) {
			var paint = run.paint;
			var color = paint.color, decorationColor = paint.decorationColor, mark = paint.mark;
			hash = hash * 31 + run.start * 7 + run.end + paint.decoration.bits;
			if (color != null) hash = hash * 31 + color.toRgbaInt();
			if (decorationColor != null) hash = hash * 31 + decorationColor.toRgbaInt();
			if (mark != null) hash = hash * 31 + mark.toRgbaInt();
		}
		return hash;
	}

	/**
	 * The runs of the text truncation shows of a text of `total` characters with these runs: its first `prefix`
	 * characters, an ellipsis, and its characters from `suffixStart` on. Each run keeps its style and paint up to the
	 * ellipsis, which takes those of the character it follows, or of the first one after it when it follows none.
	 */
	public function cut(prefix:Int, suffixStart:Int, total:Int):TextRuns {
		var delta = prefix + 1 - suffixStart;
		var follows = prefix > 0 ? prefix - 1 : suffixStart < total ? suffixStart : 0;
		var shaped:Array<TextShapingRun> = [];
		if (shaping.length > 0) {
			var ellipsis = shaping[0].style;
			for (run in shaping) {
				if (run.start <= follows && follows < run.end) ellipsis = run.style;
				if (run.start < prefix) shaped.push(run.withRange(run.start, run.end.min(prefix)));
			}
			shaped.push(TextShapingRun(prefix, prefix + 1, ellipsis));
			for (run in shaping) {
				if (run.end > suffixStart && run.end > run.start)
					shaped.push(run.withRange(run.start.max(suffixStart) + delta, run.end + delta));
			}
		}
		var painted:Array<TextPaintRun> = [];
		for (run in paint) {
			if (run.start < prefix) painted.push(run.withRange(run.start, run.end.min(prefix)));
		}
		for (run in paint) {
			if (run.start <= follows && follows < run.end) {
				var last = painted.length > 0 ? painted[painted.length - 1] : null;
				// The run the ellipsis follows goes on over it.
				if (last != null && last.end == prefix && last.samePaint(run)) {
					painted[painted.length - 1] =
						run.withRange(last.start, prefix + 1);
				}
				else {
					painted.push(run.withRange(prefix, prefix + 1));
				}
				break;
			}
		}
		for (run in paint) {
			if (run.end > suffixStart) painted.push(run.withRange(run.start.max(suffixStart) + delta, run.end + delta));
		}
		return TextRuns(shaped, painted);
	}

	/** The runs of an empty text that these runs' text is cut to: its first character's style, and no paint. */
	public function emptied():TextRuns
		return TextRuns(shaping.length == 0 ? null : [shaping[0].withRange(0, 0)]);

	static final NoShaping:Array<TextShapingRun> = [];
	static final NoPaint:Array<TextPaintRun> = [];
}
