package haxeon.ui;

/**
 * Keys that order a list and are only compared, with room left between them, so a member coming or going leaves the
 * others theirs: what changes when a list changes is the members that came, not every member after them. NativeKit
 * orders accessibility siblings by such keys, and NativeKit UI paints a stacking context's members by them.
 */
internal class OrderKeys {
	/** The key of a member that has none yet. */
	public static inline final Unordered:Int = -1;

	/** Keys stay below this: a Java int carries them on Android. */
	public static inline final Limit:Int = 0x7fffffff;

	/** Room left between keys given in a run. */
	static inline final Spacing:Int = 65536;

	/** Where keys start when a list is numbered afresh: mid-range, with room both ways. */
	static inline final Center:Int = 1 << 30;

	/** Whether `keys` already increase strictly between `low` and `high`: then `order` would keep them all. */
	public static function ordered(keys:Array<Int>, low:Int = Unordered, high:Int = Limit):Bool {
		var last = low;
		for (key in keys) {
			if (key <= last || key >= high) return false;
			last = key;
		}
		return true;
	}

	/**
	 * Makes `keys`, a list's members' keys in order (`Unordered` for a member without one), increase strictly between
	 * `low` and `high`, the keys of the kept members either side when only a part of the list is ordered. A key stays
	 * when the longest increasing run of keys in bounds holds it; the others take keys in the gaps around them, beside
	 * the kept neighbour when a gap is open-ended, so a window sliding over a list keeps the keys of the members that
	 * stay. Without room, an unbounded list is numbered afresh and a bounded one returns false, for the caller to
	 * order the whole list.
	 */
	public static function order(keys:Array<Int>, low:Int = Unordered, high:Int = Limit):Bool {
		if (ordered(keys, low, high)) return true;
		var count = keys.length;
		// New siblings and sliding windows usually have just one gap among already
		// ordered keys. Fill it directly without allocating the sorting tables.
		var first = -1, end = -1, last = low, single = true;
		for (index in 0...count) {
			var key = keys[index];
			if (key <= low || key >= high) {
				keys[index] = Unordered;
				if (first < 0) first = index;
				else if (end != index) single = false;
				end = index + 1;
			} else {
				if (key <= last) single = false;
				last = key;
			}
		}
		if (single && first >= 0 && fillGap(keys, first, end, low, high)) return true;
		// The longest strictly increasing run of kept keys (patience sorting, with links back).
		var tails:Array<Int> = [], links:Array<Int> = [for (_ in 0...count) -1];
		for (index in 0...count) {
			var key = keys[index];
			if (key == Unordered) continue;
			var bottom = 0, top = tails.length;
			while (bottom < top) {
				var middle = (bottom + top) >> 1;
				if (keys[tails[middle]] < key) bottom = middle + 1;
				else top = middle;
			}
			if (bottom > 0) links[index] = tails[bottom - 1];
			if (bottom == tails.length) tails.push(index);
			else tails[bottom] = index;
		}
		var keep = [for (_ in 0...count) false];
		var at = tails.length == 0 ? -1 : tails[tails.length - 1];
		while (at >= 0) {
			keep[at] = true;
			at = links[at];
		}
		for (index in 0...count) {
			if (!keep[index]) keys[index] = Unordered;
		}
		return fillGaps(keys, keep, low, high);
	}

	/**
	 * Fills `keys` where `keep` is false with increasing keys between the kept ones and `low` and `high`. A gap too
	 * narrow for its members has a window of its neighbours spaced again around it, doubling until the window has room,
	 * so repeated insertions at one place move a few keys at a time, not the whole list; false when even the whole list
	 * has no room within bounds, and an unbounded list is then numbered afresh.
	 */
	static function fillGaps(keys:Array<Int>, keep:Array<Bool>, low:Int, high:Int):Bool {
		var index = 0, count = keys.length;
		while (index < count) {
			if (keep[index]) {
				index++;
				continue;
			}
			var end = index;
			while (end < count && !keep[end]) end++;
			if (!fillGap(keys, index, end, low, high)) {
				// Space the members of a window around the gap evenly between the kept keys outside it.
				var from = index - 1, to = end;
				while (true) {
					var below = from < 0 ? low : keys[from];
					var above = to >= count ? high : keys[to];
					var members = to - from - 1;
					if (above - below - 1 >= members * MinimumStep) {
						if (below == Unordered && above == Limit) {
							var first = Center - Spacing * (members >> 1);
							for (offset in 0...members) keys[from + 1 + offset] = first + Spacing * offset;
						} else if (below == Unordered) {
							var step = ((above - below - 1) / members).min(Spacing).toInt();
							for (offset in 0...members) keys[from + 1 + offset] = above - step * (members - offset);
						} else if (above == Limit) {
							var step = ((above - below - 1) / members).min(Spacing).toInt();
							for (offset in 0...members) keys[from + 1 + offset] = below + step * (offset + 1);
						} else {
							var step = ((above - below) / (members + 1)).toInt();
							for (offset in 0...members) keys[from + 1 + offset] = below + step * (offset + 1);
						}
						for (offset in 0...members) keep[from + 1 + offset] = true;
						break;
					}
					if (from < 0 && to >= count) {
						if (low != Unordered || high != Limit) return false;
						var first = Center - Spacing * (count >> 1);
						for (offset in 0...count) {
							keys[offset] = first + Spacing * offset;
							keep[offset] = true;
						}
						return true;
					}
					var width = to - from;
					from = (from - width).max(-1);
					to = count.min(to + width);
				}
				end = to;
			}
			index = end;
		}
		return true;
	}

	/** The least step between keys a window is spaced with: room for several insertions before it is spaced again. */
	static inline final MinimumStep:Int = 1024;

	/** Fills the gap of members `index` to `end` between its kept neighbours, or `low` and `high`; false without room. */
	static function fillGap(keys:Array<Int>, index:Int, end:Int, low:Int, high:Int):Bool {
		var count = keys.length;
		var missing = end - index;
		var below = index == 0 ? low : keys[index - 1];
		var above = end == count ? high : keys[end];
		if (above - below - 1 < missing) return false;
		var openBelow = below == Unordered, openAbove = above == Limit;
		if (openBelow && openAbove) {
			var first = Center - Spacing * (missing >> 1);
			for (offset in 0...missing) keys[index + offset] = first + Spacing * offset;
		} else if (openBelow) {
			var step = ((above - below - 1) / missing).min(Spacing).toInt();
			for (offset in 0...missing) keys[index + offset] = above - step * (missing - offset);
		} else if (openAbove) {
			var step = ((above - below - 1) / missing).min(Spacing).toInt();
			for (offset in 0...missing) keys[index + offset] = below + step * (offset + 1);
		} else {
			var step = ((above - below) / (missing + 1)).toInt();
			if (step < 1) return false;
			for (offset in 0...missing) keys[index + offset] = below + step * (offset + 1);
		}
		return true;
	}
}
