package haxeon.ui;

/** Where a grid container's child goes (ADR 0049): its column and row placements. */
struct GridItem implements Hashable {
	/** Its columns. */
	public final column:GridPlacement;

	/** Its rows. */
	public final row:GridPlacement;

	/** An item placed by `column` and `row`, each the next free cell by default. */
	public function new(?column:GridPlacement, ?row:GridPlacement) {
		this.column = column ?? GridPlacement.auto();
		this.row = row ?? GridPlacement.auto();
	}

	/** An item at column `column` and row `row`, spanning `columnSpan` columns and `rowSpan` rows. */
	public static function at(column:Int, row:Int, columnSpan:Int = 1, rowSpan:Int = 1):GridItem
		return GridItem(GridPlacement.at(column, columnSpan), GridPlacement.at(row, rowSpan));

	/** An item in the next free cells, spanning `columnSpan` columns and `rowSpan` rows. */
	public static function spanning(columnSpan:Int, rowSpan:Int = 1):GridItem
		return GridItem(GridPlacement.auto(columnSpan), GridPlacement.auto(rowSpan));
}

/** Where a grid item goes on one axis: from a track, counted from 0, or the next free one, across `span` tracks. */
struct GridPlacement implements Hashable {
	/** Its first track, or -1 to take the next free one. */
	public final start:Int;

	/** How many tracks it spans, at least one. */
	public final span:Int;

	function new(start:Int, span:Int) {
		if (span < 1) throw Exception("A grid item spans at least one track");
		this.start = start;
		this.span = span;
	}

	/** The next free tracks, `span` of them. */
	public static function auto(span:Int = 1):GridPlacement return GridPlacement(-1, span);

	/** From track `start`, counted from 0, across `span` tracks. */
	public static function at(start:Int, span:Int = 1):GridPlacement {
		if (start < 0) throw Exception("A grid item's track is counted from 0");
		return GridPlacement(start, span);
	}

	/** Whether it takes the next free track rather than a given one. */
	public inline function isAuto():Bool return start < 0;
}
