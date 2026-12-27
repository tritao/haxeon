package haxeon.ui;

/**
 * The tracks of a grid container (ADR 0049): its columns, its explicit rows, and the track rows past those take. Immutable:
 * the factories copy the lists they are given. Two templates are equal when their tracks are, so a template built again
 * each frame is no change to the style. Its sizes count one unit (ADR 0050): in ems or rems, the style builder turns
 * the template into pixels, so a label column of `GridTrack.fit(8)` in rems grows with the user's text size.
 */
struct GridTemplate implements Hashable {
	/** The column tracks; a fill grid's one column is the track it repeats. */
	public final columns:Array<GridTrack>;

	/** The explicit row tracks. */
	public final rows:Array<GridTrack>;

	/** The track of each row past the explicit ones. */
	public final autoRows:GridTrack;

	/** For a fill grid, the least width of its repeated columns; 0 for a grid of explicit columns. */
	public final fillWidth:Float;

	/** The unit of its tracks' sizes, minimums and maximums and of `fillWidth`; a fraction's weight has none. */
	public final unit:LengthUnit;

	final key:Int;

	function new(columns:Array<GridTrack>, rows:Array<GridTrack>, autoRows:GridTrack, fillWidth:Float,
			unit:LengthUnit) {
		this.columns = columns;
		this.rows = rows;
		this.autoRows = autoRows;
		this.fillWidth = fillWidth;
		this.unit = unit;
		var hash = (std.Hashing.hash(fillWidth) * 31 + std.Hashing.hash(autoRows)) * 31 + std.Hashing.hash(unit);
		for (track in columns) hash = hash * 31 + std.Hashing.hash(track);
		hash = hash * 31 + columns.length;
		for (track in rows) hash = hash * 31 + std.Hashing.hash(track);
		this.key = hash * 31 + rows.length;
	}

	/**
	 * A grid of the column tracks `columns`, the explicit row tracks `rows`, and further rows of `autoRows` (fit), their
	 * sizes in `unit`.
	 */
	public static function of(columns:Array<GridTrack>, ?rows:Array<GridTrack>, ?autoRows:GridTrack,
			unit:LengthUnit = Px):GridTemplate {
		if (columns.length == 0) throw Exception("A grid needs at least one column");
		return GridTemplate(columns.copy(), rows == null ? [] : rows.copy(), autoRows ?? GridTrack.fit(), 0.0, unit);
	}

	/**
	 * A grid of as many equal columns at least `minWidth` wide as fit its width with their gaps, at least one, sharing
	 * that width; rows as `of` takes them. `minWidth` and the rows' sizes count `unit`.
	 */
	public static function fill(minWidth:Float, ?rows:Array<GridTrack>, ?autoRows:GridTrack,
			unit:LengthUnit = Px):GridTemplate {
		if (!(minWidth > 0.0) || !minWidth.isFinite()) throw Exception("A fill grid's column width must be positive");
		return GridTemplate([GridTrack.fraction(1.0, minWidth)], rows == null ? [] : rows.copy(),
			autoRows ?? GridTrack.fit(), minWidth, unit);
	}

	/**
	 * The template in pixels, `em` and `rem` the sizes of those units: itself when its unit is pixels. The style builder
	 * resolves a declared template this way; a widget that lays out a grid itself passes `BuildContext`'s sizes.
	 */
	public function pixels(em:Float, rem:Float):GridTemplate {
		var size = switch unit {
			case Px: return this;
			case Em: em;
			case Rem: rem;
		};
		return GridTemplate([for (track in columns) track.scaled(size)], [for (track in rows) track.scaled(size)],
			autoRows.scaled(size), fillWidth * size, LengthUnit.Px);
	}

	/** Whether its columns repeat to fill its width. */
	public inline function fills():Bool return fillWidth > 0.0;

	/** The track of row `row`: an explicit one, or `autoRows`. */
	public inline function rowTrack(row:Int):GridTrack return row < rows.length ? rows[row] : autoRows;

	/** Whether `other` has the same tracks. */
	public function equals(other:GridTemplate):Bool {
		if (key != other.key || fillWidth != other.fillWidth || unit != other.unit || autoRows != other.autoRows
			|| columns.length != other.columns.length || rows.length != other.rows.length) {
			return false;
		}
		for (i in 0...columns.length) {
			if (columns[i] != other.columns[i]) return false;
		}
		for (i in 0...rows.length) {
			if (rows[i] != other.rows[i]) return false;
		}
		return true;
	}

	/** A hash of its tracks, computed once. */
	public function hash():Int return key;
}

/** One column or row of a grid: a fixed size, its content's, or a share of what the other tracks leave. */
struct GridTrack implements Hashable {
	/** How the track takes its size. */
	public final sizing:GridTrackSizing;

	/** The size of a fixed track, the weight of a fraction. */
	public final value:Float;

	/** The least size of a fit or fraction track; its items' minimums can raise it. */
	public final min:Float;

	/** The greatest size of a fit track; zero means unbounded. */
	public final max:Float;

	function new(sizing:GridTrackSizing, value:Float, min:Float, max:Float) {
		if (!(value >= 0.0) || !(min >= 0.0) || !(max >= 0.0) || !value.isFinite() || !min.isFinite()
			|| !max.isFinite()) {
			throw Exception("A grid track's sizes must be finite and not negative");
		}
		this.sizing = sizing;
		this.value = value;
		this.min = min;
		this.max = max;
	}

	/** Exactly `size`, in its template's unit. */
	public static function fixed(size:Float):GridTrack return GridTrack(GridTrackSizing.Fixed, size, size, 0.0);

	/** As large as the largest of its items, within `min` and `max` (0 for no maximum). */
	public static function fit(min:Float = 0.0, max:Float = 0.0):GridTrack
		return GridTrack(GridTrackSizing.Fit, 0.0, min, max);

	/** A share by `weight` of what the other tracks and the gaps leave, never below `min`. */
	public static function fraction(weight:Float = 1.0, min:Float = 0.0):GridTrack {
		if (!(weight > 0.0)) throw Exception("A fraction track's weight must be positive");
		return GridTrack(GridTrackSizing.Fraction, weight, min, 0.0);
	}

	/* The track with its sizes times `size`; a fraction keeps its weight. */
	@:allow(haxeon.ui.GridTemplate)
	function scaled(size:Float):GridTrack
		return GridTrack(sizing, sizing == GridTrackSizing.Fixed ? value * size : value, min * size, max * size);
}

/** How a grid track takes its size. */
enum GridTrackSizing implements Hashable {
	/** A fixed size (`GridTrack.fixed`). */
	Fixed;

	/** Its items' size (`GridTrack.fit`). */
	Fit;

	/** A share of the room left (`GridTrack.fraction`). */
	Fraction;
}
