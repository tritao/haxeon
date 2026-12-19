package haxeon.ui.widgets.collections;

/**
 * Computes a bounded materialization window for a fixed-extent collection.
 * The range is half-open: first is inclusive and last is exclusive.
 */
internal class VirtualViewport {
	public final itemCount:Int;
	public final itemExtent:Float;
	public final viewportExtent:Float;
	public final offset:Float;
	public final first:Int;
	public final last:Int;

	public var count(get, never):Int;
	inline function get_count():Int
		return last - first;

	/**
	 * Creates a fixed-extent materialization window. The defaults preserve the
	 * list behavior of one leading and one trailing overscan item.
	 */
	public function new(itemCount:Int, itemExtent:Float, viewportExtent:Float, offset:Float,
			leadingOverscan:Int = 1, trailingOverscan:Int = 1) {
		if (itemCount < 0 || itemExtent <= 0.0 || viewportExtent <= 0.0 || !finite(itemExtent)
			|| !finite(viewportExtent) || !finite(offset) || offset < 0.0 || leadingOverscan < 0
			|| trailingOverscan < 0)
			throw new Exception("Virtual viewport requires finite non-negative dimensions and overscan");
		this.itemCount = itemCount;
		this.itemExtent = itemExtent;
		this.viewportExtent = viewportExtent;
		this.offset = clampOffset(itemCount, itemExtent, viewportExtent, offset);

		if (itemCount == 0) {
			first = 0;
			last = 0;
		} else {
			var visibleFirst = (this.offset / itemExtent).toInt();
			var visibleLast = ((this.offset + viewportExtent) / itemExtent).toInt() + 1;
			first = (visibleFirst - leadingOverscan).max(0);
			last = itemCount.min(visibleLast + trailingOverscan);
		}
	}

	public function contains(index:Int):Bool
		return index >= first && index < last;

	static function clampOffset(itemCount:Int, itemExtent:Float, viewportExtent:Float,
			offset:Float):Float {
		var contentExtent = itemCount * itemExtent;
		var maxOffset = (contentExtent - viewportExtent).max(0.0);
		return offset.min(maxOffset);
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/** Shared materialization policy for virtual collection controls. */
class VirtualizationPolicy {
	/** How many items before the visible ones are built, so scrolling back shows them at once. */
	public final leadingOverscan:Int;
	/** How many items after the visible ones are built. */
	public final trailingOverscan:Int;

	/** A policy building `leadingOverscan` and `trailingOverscan` items beyond the visible ones. */
	public function new(leadingOverscan:Int = 1, trailingOverscan:Int = 1) {
		if (leadingOverscan < 0 || trailingOverscan < 0)
			throw new Exception("Virtualization overscan must be non-negative");
		this.leadingOverscan = leadingOverscan;
		this.trailingOverscan = trailingOverscan;
	}

	internal function fixed(itemCount:Int, itemExtent:Float, viewportExtent:Float,
			offset:Float):VirtualViewport
		return new VirtualViewport(itemCount, itemExtent, viewportExtent, offset,
			leadingOverscan, trailingOverscan);

	internal function variable(extents:Array<Float>, viewportExtent:Float,
			offset:Float):VirtualExtentViewport
		return new VirtualExtentViewport(extents, viewportExtent, offset,
			leadingOverscan, trailingOverscan);
}

/**
 * Computes a bounded materialization window for variable-extent items.
 * Offsets are indexed by item start, and the materialized range is half-open.
 */
internal class VirtualExtentViewport {
	public final itemCount:Int;
	public var viewportExtent(default, null):Float = 0.0;
	public var offset(default, null):Float = 0.0;
	public final totalExtent:Float;
	public var first(default, null):Int = 0;
	public var last(default, null):Int = 0;
	final offsets:Array<Float>;

	public var count(get, never):Int;
	inline function get_count():Int
		return last - first;

	public function new(extents:Array<Float>, viewportExtent:Float, offset:Float,
			leadingOverscan:Int = 1, trailingOverscan:Int = 1) {
		if (extents == null || viewportExtent <= 0.0 || !finite(viewportExtent) || !finite(offset) || offset < 0.0
			|| leadingOverscan < 0 || trailingOverscan < 0)
			throw new Exception("Variable virtual viewport requires finite dimensions and overscan");
		itemCount = extents.length;
		var builtOffsets:Array<Float> = [0.0];
		for (extent in extents) {
			if (extent <= 0.0 || !finite(extent))
				throw new Exception("Variable virtual viewport extents must be finite and positive");
			var nextOffset = builtOffsets[builtOffsets.length - 1] + extent;
			if (!finite(nextOffset))
				throw new Exception("Variable virtual viewport total extent must be finite");
			builtOffsets.push(nextOffset);
		}
		offsets = builtOffsets;
		totalExtent = offsets[offsets.length - 1];
		update(viewportExtent, offset, leadingOverscan, trailingOverscan);
	}

	/** Repositions this extent index without rebuilding its prefix-offset cache. */
	public function update(viewportExtent:Float, offset:Float,
			leadingOverscan:Int = 1, trailingOverscan:Int = 1):Void {
		if (viewportExtent <= 0.0 || !finite(viewportExtent) || !finite(offset) || offset < 0.0 || leadingOverscan < 0
			|| trailingOverscan < 0)
			throw new Exception("Variable virtual viewport requires finite dimensions and overscan");
		this.viewportExtent = viewportExtent;
		this.offset = offset.min((totalExtent - viewportExtent).max(0.0));
		if (itemCount == 0) {
			first = 0;
			last = 0;
			return;
		}

		var visibleFirst = upperBound(this.offset) - 1;
		var visibleLast = upperBound(this.offset + viewportExtent);
		first = (visibleFirst - leadingOverscan).max(0);
		last = itemCount.min(visibleLast + trailingOverscan);
	}

	/** Returns the item start offset, or the content end for itemCount. */
	public function startOffset(index:Int):Float {
		if (index < 0 || index > itemCount)
			throw new Exception("Virtual viewport offset index is out of range");
		return offsets[index];
	}

	public function contains(index:Int):Bool
		return index >= first && index < last;

	function upperBound(value:Float):Int {
		var low = 0;
		var high = offsets.length;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (offsets[middle] <= value)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}

/**
 * Estimated prefix metrics for a large variable-extent collection.
 *
 * Unknown items use the model's estimate. Measured items contribute a sparse
 * delta through a Fenwick tree, so prefix offsets remain logarithmic without
 * asking the model for every item up front.
 */
internal class VirtualExtentIndex {
	public final itemCount:Int;
	public final estimatedExtent:Float;
	public var viewportExtent(default, null):Float;
	public var offset(default, null):Float;
	public var first(default, null):Int;
	public var last(default, null):Int;

	final deltas:Array<Float>;
	final measured:Map<Int, Float>;
	var deltasInitialized:Bool;
	final totalExtentOverride:Null<Float>;

	public var totalExtent(get, never):Float;
	inline function get_totalExtent():Float
		return totalExtentOverride == null
			? itemCount * estimatedExtent + prefixDelta(itemCount) : cast totalExtentOverride;

	public var count(get, never):Int;
	inline function get_count():Int
		return last - first;

	public function new(itemCount:Int, estimatedExtent:Float, viewportExtent:Float, offset:Float,
			leadingOverscan:Int = 1, trailingOverscan:Int = 1,
			totalExtent:Null<Float> = null) {
		var invalidTotal = false;
		if (totalExtent != null) {
			var total:Float = cast totalExtent;
			invalidTotal = total < 0.0 || !finite(total) || (itemCount > 0 && total <= 0.0);
		}
		if (itemCount < 0 || estimatedExtent <= 0.0 || !finite(estimatedExtent) || viewportExtent <= 0.0
			|| !finite(viewportExtent) || !finite(offset) || offset < 0.0 || leadingOverscan < 0 || trailingOverscan < 0
			|| invalidTotal)
			throw new Exception("Estimated virtual extent index requires finite dimensions and overscan");
		this.itemCount = itemCount;
		this.estimatedExtent = estimatedExtent;
		this.viewportExtent = viewportExtent;
		this.offset = 0.0;
		this.first = 0;
		this.last = 0;
		this.totalExtentOverride = totalExtent;
		deltas = [];
		deltasInitialized = false;
		measured = new Map();
		update(viewportExtent, offset, leadingOverscan, trailingOverscan);
	}

	/** Applies a measured extent and updates all following prefix offsets. Returns whether the extent changed. */
	public function setExtent(index:Int, extent:Float):Bool {
		if (index < 0 || index >= itemCount || extent <= 0.0 || !finite(extent))
			throw new Exception("Estimated virtual extent index received an invalid item extent");
		var previous = measured.exists(index) ? measured.get(index) : estimatedExtent;
		measured.set(index, extent);
		var delta = extent - previous;
		if (delta == 0.0)
			return false;
		ensureDeltas();
		var cursor = index + 1;
		while (cursor <= itemCount) {
			deltas[cursor] += delta;
			cursor += (cursor & -cursor);
		}
		return true;
	}

	public function extentAt(index:Int):Float {
		if (index < 0 || index >= itemCount)
			throw new Exception("Estimated virtual extent index is out of range");
		var value = measured.get(index);
		return value == null ? estimatedExtent : value;
	}

	/** Repositions the window using estimated and measured prefix metrics. */
	public function update(viewportExtent:Float, offset:Float,
			leadingOverscan:Int = 1, trailingOverscan:Int = 1):Void {
		if (viewportExtent <= 0.0 || !finite(viewportExtent) || !finite(offset) || offset < 0.0 || leadingOverscan < 0
			|| trailingOverscan < 0)
			throw new Exception("Estimated virtual extent index requires finite dimensions and overscan");
		this.viewportExtent = viewportExtent;
		this.offset = offset.min((totalExtent - viewportExtent).max(0.0));
		if (itemCount == 0) {
			first = 0;
			last = 0;
			return;
		}
		var visibleFirst = upperBound(this.offset) - 1;
		var visibleLast = upperBound(this.offset + viewportExtent);
		first = (visibleFirst - leadingOverscan).max(0);
		last = itemCount.min(visibleLast + trailingOverscan);
	}

	/** Returns the estimated/measured start offset, or content end at itemCount. */
	public function startOffset(index:Int):Float {
		if (index < 0 || index > itemCount)
			throw new Exception("Estimated virtual extent offset index is out of range");
		if (index == itemCount && totalExtentOverride != null)
			return cast totalExtentOverride;
		return index * estimatedExtent + prefixDelta(index);
	}

	/**
	 * Updates the visible window and, for variable-height models, measures visible extents while preserving the
	 * scroll anchor. Uniform models and steady-state frames where no extents changed return after a single update.
	 */
	public function measurePreservingAnchor(viewportExtent:Float,
			controller:haxeon.ui.widgets.scroll.ScrollController, leadingOverscan:Int, trailingOverscan:Int,
			uniform:Bool, measure:(Int, Int) -> Bool):Void {
		update(viewportExtent, controller.offsetY, leadingOverscan, trailingOverscan);
		if (itemCount == 0 || uniform) return;
		var anchorOffset = offset;
		var anchorIndex = indexAtOffset(anchorOffset);
		var anchorLocalOffset = anchorOffset - startOffset(anchorIndex);
		var changed = measure(first, last);
		if (!changed) return;
		update(viewportExtent, controller.offsetY, leadingOverscan, trailingOverscan);
		if (measure(first, last))
			update(viewportExtent, controller.offsetY, leadingOverscan, trailingOverscan);
		var correctedOffset = startOffset(anchorIndex) + anchorLocalOffset;
		if ((correctedOffset - controller.offsetY).abs() > 0.00001) {
			controller.jumpTo(controller.offsetX, correctedOffset);
			update(viewportExtent, controller.offsetY, leadingOverscan, trailingOverscan);
		}
	}

	/** Returns the item containing an offset, clamped to the last item. */
	public function indexAtOffset(value:Float):Int {
		if (!finite(value) || value < 0.0)
			throw new Exception("Estimated virtual extent offset must be finite and non-negative");
		if (itemCount == 0)
			return 0;
		var clamped = value.min(totalExtent.max(0.0));
		var index = upperBound(clamped) - 1;
		return (itemCount - 1).min(index).max(0);
	}

	function upperBound(value:Float):Int {
		var low = 0;
		var high = itemCount + 1;
		while (low < high) {
			var middle = (low + high) >> 1;
			if (startOffset(middle) <= value)
				low = middle + 1;
			else
				high = middle;
		}
		return low;
	}

	function prefixDelta(count:Int):Float {
		if (!deltasInitialized)
			return 0.0;
		var result = 0.0;
		var cursor = count;
		while (cursor > 0) {
			result += deltas[cursor];
			cursor -= (cursor & -cursor);
		}
		return result;
	}

	function ensureDeltas():Void {
		if (deltasInitialized)
			return;
		for (_ in 0...(itemCount + 1))
			deltas.push(0.0);
		deltasInitialized = true;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}
