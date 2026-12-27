package haxeon.ui.layout;

import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.GridTemplate.GridTrackSizing;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutAxis.LayoutSizing;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.layout.LayoutSolver.LayoutBox;

/**
 * A grid container's layout (ADR 0049), kept on its box across solves: where its items go, and its columns and rows.
 * The solver calls it in its own passes: `fit` on each axis as it fits sizes up, `assign` as it gives sizes down, and
 * `arrange` as it places children. Columns are sized in the width pass and rows in the height pass, from the children's
 * fits on that axis, so rows see the heights text takes at its column's width.
 *
 * A grid that is kept but given a new size assigns its tracks again from the fits it kept, as its children's are
 * unchanged; one that is fitted again places its items again, as cheap as fitting them.
 */
internal class GridLayout {
	/** The columns and rows as last fitted and assigned. */
	public final columns:GridTracks = GridTracks();
	public final rows:GridTracks = GridTracks();

	/** Per child, as the box lists them: its first column and row and its spans; a column of -1 for an absolute child. */
	final column:Array<Int> = [];
	final columnSpan:Array<Int> = [];
	final row:Array<Int> = [];
	final rowSpan:Array<Int> = [];

	/** The columns the items were last placed in, and the rows that placement takes. */
	var placedColumns:Int = 0;
	var rowCount:Int = 0;

	/** Scratch: the cells taken while placing, row by row; each row's shared baseline while arranging. */
	final taken:Array<Bool> = [];
	final rowBaselines:Array<Float> = [];
	final rowHasBaseline:Array<Bool> = [];

	public function new() {}

	static inline function isAbsolute(box:LayoutBox):Bool
		return box.node.storedStyle.positioning == LayoutPositioning.Absolute;

	/** The track of column or row `index`. */
	static inline function trackOf(template:GridTemplate, horizontal:Bool, index:Int):GridTrack
		return horizontal ? template.columns[template.fills() ? 0 : index] : template.rowTrack(index);

	// Placement

	/** Places the items in `columnCount` columns: those with both starts first, then those with a row, then the rest. */
	function place(box:LayoutBox, template:GridTemplate, columnCount:Int):Void {
		var children = box.children, count = children.length;
		placedColumns = columnCount;
		rowCount = template.rows.length;
		column.resize(count);
		columnSpan.resize(count);
		row.resize(count);
		rowSpan.resize(count);
		taken.truncate(0);
		for (k in 0...count) {
			var childBox = children[k];
			if (isAbsolute(childBox)) {
				column[k] = -1;
				continue;
			}
			var item = childBox.node.storedStyle.gridItem;
			var span = item.column.span.min(columnCount);
			columnSpan[k] = span;
			rowSpan[k] = item.row.span;
			if (!item.column.isAuto() && !item.row.isAuto()) {
				take(k, item.column.start.min(columnCount - span),
					item.row.start);
			}
			else {
				column[k] = -2;
			}
		}
		for (k in 0...count) {
			if (column[k] != -2) continue;
			var item = children[k].node.storedStyle.gridItem;
			if (item.row.isAuto()) continue;
			// Locked to a row: its first free run there, else over the row's first cells.
			var at = item.row.start, span = columnSpan[k], found = 0;
			while (found + span <= columnCount && !free(at, found, span, rowSpan[k])) found++;
			take(k, found + span <= columnCount ? found : 0, at);
		}
		var cursorRow = 0, cursorColumn = 0;
		for (k in 0...count) {
			if (column[k] != -2) continue;
			var item = children[k].node.storedStyle.gridItem;
			var span = columnSpan[k], spanRows = rowSpan[k];
			var r = cursorRow, c = cursorColumn;
			if (!item.column.isAuto()) {
				c = item.column.start.min(columnCount - span);
				if (c < cursorColumn) r++;
				while (!free(r, c, span, spanRows)) r++;
			} else {
				while (true) {
					if (c + span > columnCount) {
						r++;
						c = 0;
					} else if (free(r, c, span, spanRows)) break;
					else c++;
				}
			}
			take(k, c, r);
			cursorRow = r;
			cursorColumn = c + span;
		}
	}

	function free(atRow:Int, atColumn:Int, span:Int, spanRows:Int):Bool {
		for (r in atRow...atRow + spanRows) {
			var base = r * placedColumns;
			if (base >= taken.length) return true;
			for (c in atColumn...atColumn + span) {
				if (base + c < taken.length && taken[base + c]) return false;
			}
		}
		return true;
	}

	function take(k:Int, atColumn:Int, atRow:Int):Void {
		column[k] = atColumn;
		row[k] = atRow;
		var end = atRow + rowSpan[k];
		if (end > rowCount) rowCount = end;
		var needed = end * placedColumns;
		while (taken.length < needed) taken.push(false);
		for (r in atRow...end) {
			for (c in atColumn...atColumn + columnSpan[k]) taken[r * placedColumns + c] = true;
		}
	}

	// Fitting

	/**
	 * Fits the tracks along `horizontal` from the children's fits there, and leaves the grid's content fit and minimum,
	 * without padding, in the tracks' `content` and `minimum`. A grid of explicit columns places its items first.
	 */
	public function fit(box:LayoutBox, horizontal:Bool):Void {
		var template = box.node.storedStyle.grid;
		if (template == null) return;
		var gap = LayoutSolver.gapAlong(box.node, horizontal);
		if (horizontal && template.fills()) {
			fitFill(box, template, gap);
			return;
		}
		if (horizontal) place(box, template, template.columns.length);
		fitTracks(box, template, horizontal, gap);
	}

	/** A fill grid's width fit: all its items in one row of equal columns, and at least one column as its minimum. */
	function fitFill(box:LayoutBox, template:GridTemplate, gap:Float):Void {
		var minWidth = template.fillWidth, widest = minWidth, least = minWidth, count = 0;
		for (childBox in box.children) {
			if (isAbsolute(childBox)) continue;
			var span = childBox.node.storedStyle.gridItem.column.span;
			count += span;
			var each = (childBox.fitWidth - gap * (span - 1)) / span;
			if (each > widest) widest = each;
			if (childBox.minWidth > least) least = childBox.minWidth;
		}
		columns.content = count == 0 ? 0.0 : widest * count + gap * (count - 1);
		columns.minimum = count == 0 ? 0.0 : least;
	}

	function fitTracks(box:LayoutBox, template:GridTemplate, horizontal:Bool, gap:Float):Void {
		var tracks = horizontal ? columns : rows;
		var count = horizontal ? placedColumns : rowCount;
		tracks.resize(count);
		var fit = tracks.fit, least = tracks.least;
		for (t in 0...count) {
			var track = trackOf(template, horizontal, t);
			fit[t] = least[t] = track.sizing == GridTrackSizing.Fixed ? track.value : track.min;
		}
		var children = box.children, widest = 1;
		for (k in 0...children.length) {
			if (column[k] < 0) continue;
			var span = horizontal ? columnSpan[k] : rowSpan[k];
			if (span > widest) widest = span;
			if (span != 1) continue;
			var t = horizontal ? column[k] : row[k];
			if (trackOf(template, horizontal, t).sizing == GridTrackSizing.Fixed) continue;
			var childBox = children[k];
			var size = horizontal ? childBox.fitWidth : childBox.fitHeight;
			var minimum = horizontal ? childBox.minWidth : childBox.minHeight;
			if (size > fit[t]) fit[t] = size;
			if (minimum > least[t]) least[t] = minimum;
		}
		// Items spanning several tracks add what they need beyond them, the fewest tracks spanned first.
		for (span in 2...widest + 1) {
			for (k in 0...children.length) {
				if (column[k] < 0 || (horizontal ? columnSpan[k] : rowSpan[k]) != span) continue;
				var childBox = children[k], start = horizontal ? column[k] : row[k];
				var spanned = gap * (span - 1), spannedLeast = spanned;
				for (t in start...start + span) {
					spanned += fit[t];
					spannedLeast += least[t];
				}
				spreadExcess(fit, template, horizontal, start, span,
					(horizontal ? childBox.fitWidth : childBox.fitHeight) - spanned);
				spreadExcess(least, template, horizontal, start, span,
					(horizontal ? childBox.minWidth : childBox.minHeight) - spannedLeast);
			}
		}
		var fixedAndFit = 0.0, fractionEach = 0.0, weights = 0.0, minimum = 0.0;
		for (t in 0...count) {
			var track = trackOf(template, horizontal, t);
			if (track.sizing == GridTrackSizing.Fit && track.max > 0.0) {
				fit[t] = fit[t].min(track.max);
				least[t] = least[t].min(track.max);
			}
			if (least[t] > fit[t]) fit[t] = least[t];
			if (track.sizing == GridTrackSizing.Fraction) {
				// Fraction tracks together want enough that each one's share holds its content.
				fractionEach = fractionEach.max(fit[t] / track.value);
				weights += track.value;
			} else {
				fixedAndFit += fit[t];
			}
			minimum += least[t];
		}
		var gaps = count > 1 ? gap * (count - 1) : 0.0;
		tracks.content = fixedAndFit + fractionEach * weights + gaps;
		tracks.minimum = minimum + gaps;
	}

	/**
	 * Adds `excess` to the tracks `start...start + span` of `sizes`: equally to their fit tracks below their maximums,
	 * what those cannot take to their fraction tracks, and none to fixed ones.
	 */
	static function spreadExcess(sizes:Array<Float>, template:GridTemplate, horizontal:Bool, start:Int, span:Int,
			excess:Float):Void {
		var rounds = 0;
		while (excess > 0.01 && rounds++ < 64) {
			var open = 0;
			for (t in start...start + span) {
				var track = trackOf(template, horizontal, t);
				if (track.sizing == GridTrackSizing.Fit && (track.max <= 0.0 || sizes[t] < track.max)) open++;
			}
			if (open == 0) break;
			var share = excess / open, given = 0.0;
			for (t in start...start + span) {
				var track = trackOf(template, horizontal, t);
				if (track.sizing != GridTrackSizing.Fit || (track.max > 0.0 && sizes[t] >= track.max)) continue;
				var next = sizes[t] + share;
				if (track.max > 0.0 && next > track.max) next = track.max;
				given += next - sizes[t];
				sizes[t] = next;
			}
			excess -= given;
		}
		if (excess <= 0.01) return;
		var fractions = 0;
		for (t in start...start + span) {
			if (trackOf(template, horizontal, t).sizing == GridTrackSizing.Fraction) fractions++;
		}
		if (fractions == 0) return;
		for (t in start...start + span) {
			if (trackOf(template, horizontal, t).sizing == GridTrackSizing.Fraction) sizes[t] += excess / fractions;
		}
	}

	// Sizes

	/**
	 * Sizes the tracks along `horizontal` to the grid's `inner` size and its children to their cells, as a child across a
	 * flow is sized with the cell as its room; absolute children against the grid's `outer` box, as in flow. A fill grid
	 * counts its columns from the width and places its items in them.
	 */
	public function assign(box:LayoutBox, horizontal:Bool, inner:Float, outer:Float, clips:Bool):Void {
		var template = box.node.storedStyle.grid;
		if (template == null) return;
		var gap = LayoutSolver.gapAlong(box.node, horizontal);
		var tracks = horizontal ? columns : rows;
		if (horizontal && template.fills()) {
			var minWidth = template.fillWidth;
			var count = ((inner + gap + 0.0001) / (minWidth + gap)).floor().toInt().max(1);
			place(box, template, count);
			tracks.resize(count);
			var each = minWidth.max((inner - gap * (count - 1)) / count);
			for (t in 0...count) tracks.size[t] = each;
		} else {
			assignTracks(tracks, template, horizontal, clips ? inner.max(tracks.content) : inner, gap, clips);
		}
		var offset = tracks.offset, size = tracks.size;
		var at = 0.0;
		for (t in 0...tracks.count) {
			offset[t] = at;
			at += size[t] + gap;
		}
		var children = box.children;
		for (k in 0...children.length) {
			var childBox = children[k];
			var childStyle = childBox.node.storedStyle;
			var axis = horizontal ? childStyle.width : childStyle.height;
			var fit = horizontal ? childBox.fitWidth : childBox.fitHeight;
			var least = horizontal ? childBox.minWidth : childBox.minHeight;
			var result:Float;
			if (column[k] < 0) {
				result = switch axis.sizing {
					case LayoutSizing.Fixed: axis.value;
					case LayoutSizing.Percent: outer * axis.value;
					case LayoutSizing.Grow: clamp(outer, axis.min, axis.max);
					default: fit;
				}
			} else {
				var start = horizontal ? column[k] : row[k], span = horizontal ? columnSpan[k] : rowSpan[k];
				var last = start + span - 1;
				var cell = offset[last] + size[last] - offset[start];
				result = switch axis.sizing {
					case LayoutSizing.Fixed: axis.value;
					case LayoutSizing.Percent: cell * axis.value;
					case LayoutSizing.Grow: least.max(axis.max > 0.0 ? cell.min(axis.max) : cell);
					default: least.max(fit.min(cell));
				}
			}
			if (horizontal) childBox.width = result;
			else childBox.height = result;
		}
	}

	/**
	 * Sizes the tracks to `room`: fixed tracks their size and fit tracks their fit; fraction tracks share what is left by
	 * weight, one whose share is below its minimum held at it and the rest sharing again. Short of room, fit tracks give
	 * way towards their minimums, the largest first, unless the grid clips the axis.
	 */
	function assignTracks(tracks:GridTracks, template:GridTemplate, horizontal:Bool, room:Float, gap:Float,
			clips:Bool):Void {
		var count = tracks.count, fit = tracks.fit, least = tracks.least, size = tracks.size;
		var remaining = room - (count > 1 ? gap * (count - 1) : 0.0), weights = 0.0;
		for (t in 0...count) {
			var track = trackOf(template, horizontal, t);
			tracks.held[t] = false;
			if (track.sizing == GridTrackSizing.Fraction) {
				size[t] = least[t];
				weights += track.value;
			} else {
				size[t] = track.sizing == GridTrackSizing.Fixed ? track.value : fit[t];
				remaining -= size[t];
			}
		}
		var rounds = 0;
		while (weights > 0.0 && rounds++ < 64) {
			var share = remaining / weights, held = false;
			for (t in 0...count) {
				var track = trackOf(template, horizontal, t);
				if (track.sizing != GridTrackSizing.Fraction || tracks.held[t]) continue;
				if (share * track.value < least[t]) {
					tracks.held[t] = true;
					remaining -= least[t];
					weights -= track.value;
					held = true;
				}
			}
			if (held) continue;
			for (t in 0...count) {
				var track = trackOf(template, horizontal, t);
				if (track.sizing == GridTrackSizing.Fraction && !tracks.held[t]) size[t] = share * track.value;
			}
			break;
		}
		if (clips) return;
		var excess = (count > 1 ? gap * (count - 1) : 0.0) - room;
		for (t in 0...count) excess += size[t];
		var shrinkRounds = 0;
		while (excess > 0.01 && shrinkRounds++ < 64) {
			var largest = 0.0, second = 0.0, sharing = 0;
			for (t in 0...count) {
				if (trackOf(template, horizontal, t).sizing != GridTrackSizing.Fit
					|| size[t] <= least[t] + 0.01) {
					continue;
				}
				if (size[t] > largest + 0.01) {
					second = largest;
					largest = size[t];
					sharing = 1;
				} else if ((size[t] - largest).abs() <= 0.01) sharing++;
				else if (size[t] > second) second = size[t];
			}
			if (sharing == 0) return;
			var cut = (excess / sharing).min(largest - second);
			if (cut <= 0.0) cut = excess / sharing;
			var taken = 0.0;
			for (t in 0...count) {
				if (trackOf(template, horizontal, t).sizing != GridTrackSizing.Fit || size[t] <= least[t] + 0.01
					|| (size[t] - largest).abs() > 0.01) {
					continue;
				}
				var next = least[t].max(size[t] - cut);
				taken += size[t] - next;
				size[t] = next;
			}
			if (taken <= 0.0) return;
			excess -= taken;
		}
	}

	static inline function clamp(value:Float, minimum:Float, maximum:Float):Float {
		var result = value < minimum ? minimum : value;
		return maximum > 0.0 && result > maximum ? maximum : result;
	}

	// Positions

	/**
	 * Places the children in their cells, aligned there by their own alignment or the grid's, and gives the grid the
	 * baseline of its first row. Baseline-aligned items of a row share the row's baseline: the lowest of theirs from
	 * the row's top, an item without one taking its bottom.
	 */
	public function arrange(box:LayoutBox):Void {
		// The grid's style is read in place: a copy passed on would box it.
		var node = box.node;
		var inheritedY = node.storedStyle.childAlignY, inheritedX = node.storedStyle.childAlignX;
		var children = box.children;
		rowBaselines.resize(rowCount);
		rowHasBaseline.resize(rowCount);
		for (r in 0...rowCount) {
			rowBaselines[r] = 0.0;
			rowHasBaseline[r] = false;
		}
		for (k in 0...children.length) {
			if (column[k] < 0) continue;
			var childBox = children[k];
			if (!alignsBaseline(childBox, inheritedY)) continue;
			var r = row[k];
			rowBaselines[r] = rowBaselines[r].max(childBox.hasBaseline ? childBox.baseline : childBox.height);
			rowHasBaseline[r] = true;
		}
		var left = node.storedStyle.padding.left, top = node.storedStyle.padding.top;
		var firstBaseline = false;
		for (k in 0...children.length) {
			var childBox = children[k];
			var childStyle = childBox.node.storedStyle;
			if (column[k] < 0) {
				childBox.relX = childStyle.positionX;
				childBox.relY = childStyle.positionY;
				continue;
			}
			var c = column[k], r = row[k];
			var lastColumn = c + columnSpan[k] - 1, lastRow = r + rowSpan[k] - 1;
			var cellWidth = columns.offset[lastColumn] + columns.size[lastColumn] - columns.offset[c];
			var cellHeight = rows.offset[lastRow] + rows.size[lastRow] - rows.offset[r];
			childBox.relX = left + columns.offset[c]
				+ LayoutSolver.alignX(LayoutSolver.alignmentX(childStyle.alignSelfX, inheritedX),
				cellWidth - childBox.width);
			childBox.relY = top + rows.offset[r]
				+ (alignsBaseline(childBox, inheritedY) ? rowBaselines[r]
				- (childBox.hasBaseline ? childBox.baseline : childBox.height)
				: LayoutSolver.alignY(LayoutSolver.alignmentY(childStyle.alignSelfY,
				inheritedY), cellHeight - childBox.height));
			if (!firstBaseline && r == 0 && childBox.hasBaseline) {
				firstBaseline = true;
				box.hasBaseline = true;
				box.baseline = childBox.relY + childBox.baseline;
			}
		}
	}

	/** Whether `childBox` aligns by its baseline in its row: asked to, and not filling its cell's height. */
	static function alignsBaseline(childBox:LayoutBox, inherited:LayoutAlignmentY):Bool {
		var node = childBox.node;
		var sizing = node.storedStyle.height.sizing;
		return sizing != LayoutSizing.Grow && sizing != LayoutSizing.Percent
			&& LayoutSolver.alignmentY(node.storedStyle.alignSelfY, inherited) == LayoutAlignmentY.Baseline;
	}
}

/** A grid's columns or rows: per track its fit, its minimum, its size and its offset from the first. */
internal class GridTracks {
	public final fit:Array<Float> = [];
	public final least:Array<Float> = [];
	public final size:Array<Float> = [];
	public final offset:Array<Float> = [];
	/** Scratch for sharing: whether a fraction track is held at its minimum. */
	public final held:Array<Bool> = [];
	public var count:Int = 0;
	/** What the tracks and their gaps want in all, and the least they can take, as last fitted. */
	public var content:Float = 0.0;
	public var minimum:Float = 0.0;

	public function new() {}

	public function resize(count:Int):Void {
		this.count = count;
		fit.resize(count);
		least.resize(count);
		size.resize(count);
		offset.resize(count);
		held.resize(count);
	}
}
