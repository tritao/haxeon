import haxeon.editor.SumTree;
import haxeon.editor.SumTree.SeekBias;
import std.time.Instant;

private class Weight {
	public var first:Int;
	public final second:Int;

	public function new(first:Int, second:Int) {
		this.first = first;
		this.second = second;
	}
}

private struct Total implements Equatable {
	public final count:Int;
	public final first:Int;
	public final second:Int;

	public function new(count:Int, first:Int, second:Int) {
		this.count = count;
		this.first = first;
		this.second = second;
	}
}

/** Persistent SumTree checked against a plain array oracle under 10,000+ operations and snapshots. */
class SumTreeCheck {
	static var seed:Int = 987654;

	static function check(ok:Bool, label:String):Void
		if (!ok)
			throw Exception(label);

	static function random(limit:Int):Int {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		return (seed >> 8) % limit;
	}

	static function summarize(item:Weight):Total
		return Total(1, item.first, item.second);

	static function add(left:Total, right:Total):Total
		return Total(left.count + right.count, left.first + right.first, left.second + right.second);

	static function firstDimension(total:Total):Float
		return total.first;

	static function secondDimension(total:Total):Float
		return total.second;

	static function newTree(items:Array<Weight>):SumTree<Weight, Total>
		return SumTree.fromArray(items, summarize, add, Total(0, 0, 0));

	static function randomItems(count:Int):Array<Weight> {
		var result:Array<Weight> = [];
		for (_ in 0...count)
			result.push(Weight(random(4), random(7)));
		return result;
	}

	static function sameItems(tree:SumTree<Weight, Total>, expected:Array<Weight>, label:String):Void {
		var actual = tree.toArray();
		check(actual.length == expected.length && tree.length == expected.length, label + ": length");
		for (index in 0...expected.length)
			check(actual[index] == expected[index], label + ": item " + index);
		var first = 0;
		var second = 0;
		for (item in expected) {
			first += item.first;
			second += item.second;
		}
		var summary = tree.summary();
		check(summary.count == expected.length && summary.first == first && summary.second == second,
			label + ": summary");
		var problem = tree.validate();
		check(problem == null, label + ": " + problem);
	}

	static function expectedIndex(items:Array<Weight>, secondary:Bool, target:Float, bias:SeekBias):Int {
		var accumulated = 0;
		for (index in 0...items.length) {
			accumulated += secondary ? items[index].second : items[index].first;
			if (bias == SeekBias.Left ? accumulated >= target : accumulated > target)
				return index;
		}
		return items.length;
	}

	static function checkSeek(tree:SumTree<Weight, Total>, items:Array<Weight>, secondary:Bool,
			target:Float, bias:SeekBias, label:String):Void {
		var cursor = secondary ? tree.seek(secondDimension, target, bias)
			: tree.seek(firstDimension, target, bias);
		var expected = expectedIndex(items, secondary, target, bias);
		check(cursor.index == expected,
			label + ": seek " + target + " expected " + expected + " got " + cursor.index);
		check((cursor.item == null) == (expected == items.length), label + ": seek item");
		var item = cursor.item;
		if (item != null)
			check(item == items[expected], label + ": seek identity");
		var before = 0;
		var beforeSecond = 0;
		for (index in 0...expected) {
			before += items[index].first;
			beforeSecond += items[index].second;
		}
		check(cursor.start.count == expected && cursor.start.first == before
			&& cursor.start.second == beforeSecond, label + ": seek start summary");
	}

	static function checkSeeks(tree:SumTree<Weight, Total>, items:Array<Weight>, label:String):Void {
		var summary = tree.summary();
		for (_ in 0...25) {
			var firstTarget = random((summary.first + 2) * 2) / 2.0;
			var secondTarget = random((summary.second + 2) * 2) / 2.0;
			checkSeek(tree, items, false, firstTarget, SeekBias.Left, label);
			checkSeek(tree, items, false, firstTarget, SeekBias.Right, label);
			checkSeek(tree, items, true, secondTarget, SeekBias.Left, label);
			checkSeek(tree, items, true, secondTarget, SeekBias.Right, label);
		}
		if (items.length > 0) {
			var index = random(items.length);
			check(tree.get(index) == items[index], label + ": get");
			var cursor = tree.cursorAt(index);
			check(cursor.item == items[index] && cursor.index == index, label + ": cursorAt");
			cursor.next();
			check(cursor.index == index + 1, label + ": next");
			cursor.prev();
			check(cursor.index == index, label + ": prev");
		}
	}

	static function randomOperations():Void {
		for (initial in [0, 1, 15, 16, 17, 100, 700]) {
			var items = randomItems(initial);
			var tree = newTree(items);
			sameItems(tree, items, "initial " + initial);
			for (step in 0...300) {
				var start = random(items.length + 1);
				var end = start + random((items.length - start + 1).min(step % 5 == 0 ? 400 : 6));
				var inserted = randomItems(step % 7 == 0 ? random(600) : random(5));
				tree.replace(start, end, inserted);
				items = items.slice(0, start).concat(inserted).concat(items.slice(end));
				var label = "initial " + initial + " step " + step;
				sameItems(tree, items, label);
				if (step % 15 == 0)
					checkSeeks(tree, items, label);
				if (items.length > 0 && step % 3 == 0) {
					var index = random(items.length);
					var mutated = Weight(random(4), random(7));
					items[index] = mutated;
					tree.replace(index, index + 1, [mutated]);
					sameItems(tree, items, label + " single replace");
				}
			}
			tree.replace(0, items.length, []);
			sameItems(tree, [], "emptied " + initial);
		}
	}

	/** 10,000+ fuzz operations exercising insert, delete, split, merge, and persistence. */
	static function fuzzTenThousandOps():Void {
		var items = randomItems(128);
		var tree = newTree(items);
		var snapshots:Array<{tree:SumTree<Weight, Total>, items:Array<Weight>, step:Int}> = [];
		for (step in 0...10500) {
			if (step % 1000 == 0)
				snapshots.push({tree: tree.snapshot(), items: items.copy(), step: step});
			var op = random(10);
			if (op < 4) {
				// Insert 1..4 items
				var pos = random(items.length + 1);
				var added = randomItems(1 + random(4));
				tree.replace(pos, pos, added);
				items = items.slice(0, pos).concat(added).concat(items.slice(pos));
			} else if (op < 7 && items.length > 0) {
				// Delete 1..8 items
				var pos = random(items.length);
				var end = (pos + 1 + random(8)).min(items.length);
				tree.replace(pos, end, []);
				items = items.slice(0, pos).concat(items.slice(end));
			} else if (op < 9 && items.length > 0) {
				// Replace a short span
				var pos = random(items.length);
				var end = (pos + random(5)).min(items.length);
				var added = randomItems(random(5));
				tree.replace(pos, end, added);
				items = items.slice(0, pos).concat(added).concat(items.slice(end));
			} else if (items.length > 400) {
				// Trim a larger slice to exercise multi-level merges
				var pos = random(items.length - 100);
				tree.replace(pos, pos + 100, []);
				items = items.slice(0, pos).concat(items.slice(pos + 100));
			} else {
				// Bulk insert to exercise multi-level splits
				var pos = random(items.length + 1);
				var added = randomItems(40);
				tree.replace(pos, pos, added);
				items = items.slice(0, pos).concat(added).concat(items.slice(pos));
			}
			if (step % 250 == 0) {
				sameItems(tree, items, "fuzz step " + step);
				checkSeeks(tree, items, "fuzz step " + step);
			}
		}
		sameItems(tree, items, "fuzz final");
		for (snap in snapshots) {
			sameItems(snap.tree, snap.items, "persistent snapshot at step " + snap.step);
			checkSeeks(snap.tree, snap.items, "persistent snapshot seeks at step " + snap.step);
		}
	}

	/** Verifies `withReplaced`, `withRefreshed`, and `snapshot()` never mutate earlier versions. */
	static function persistence():Void {
		var items = randomItems(200);
		var v0 = newTree(items);
		var snap0 = v0.snapshot();
		var extra = randomItems(10);
		var v1 = v0.withReplaced(50, 60, extra);
		sameItems(v0, items, "withReplaced leaves original unchanged");
		sameItems(snap0, items, "snapshot matches v0");
		var expected1 = items.slice(0, 50).concat(extra).concat(items.slice(60));
		sameItems(v1, expected1, "withReplaced produces expected v1");

		// Mutate v0 in place via replace — snap0 and v1 must remain untouched.
		v0.replace(0, 100, []);
		sameItems(snap0, items, "mutating tree does not affect snapshot");
		sameItems(v1, expected1, "mutating tree does not affect derived version");

		// Refresh is path-copying too: refreshing a tree with an updated item summary does not corrupt snapshots.
		var base = randomItems(100);
		var t = newTree(base);
		var beforeSummary = t.summary();
		var snapBefore = t.snapshot();
		base[42].first += 99;
		var tRefreshed = t.withRefreshed(42);
		check(snapBefore.summary().first == beforeSummary.first,
			"withRefreshed does not alter snapshot cached summary");
		check(tRefreshed.summary().first == beforeSummary.first + 99,
			"withRefreshed updates derived tree summary");
		check(t.summary().first == beforeSummary.first,
			"withRefreshed does not alter original tree cached summary");
		t.refresh(42);
		check(t.summary().first == beforeSummary.first + 99, "refresh updates tree summary");
		check(snapBefore.summary().first == beforeSummary.first,
			"refresh still leaves snapshot cached summary untouched");
	}

	static function boundaries():Void {
		var items = randomItems(64);
		var tree = newTree(items);
		tree.replace(0, 0, randomItems(3));
		tree.replace(tree.length, tree.length, randomItems(3));
		tree.replace(16, 16, []);
		check(tree.validate() == null && tree.length == 70, "boundary inserts");
		var slice = tree.slice(14, 19);
		check(slice.length == 5 && slice[0] == tree.get(14) && slice[4] == tree.get(18), "slice");
		var cursor = tree.cursorAt(10);
		var items10 = cursor.sliceTo(firstDimension, tree.summary().first + 1);
		check(items10.length == 60 && cursor.index == 70 && cursor.item == null, "sliceTo end");
		cursor.seekIndex(40);
		check(cursor.suffix().length == 30 && cursor.index == 70, "suffix");
	}

	static function timeEdits(count:Int, edits:Int):Float {
		var items:Array<Weight> = [];
		for (index in 0...count)
			items.push(Weight(1, index % 3));
		var started = Instant.now();
		var tree = newTree(items);
		var built = started.elapsed();
		started = Instant.now();
		for (index in 0...edits) {
			var position = (index * 7919) % tree.length;
			if (index % 3 == 0)
				tree.replace(position, position, [Weight(1, 1)]);
			else if (index % 3 == 1)
				tree.replace(position, position + 1, []);
			else
				tree.replace(position, position + 1, [Weight(2, 2)]);
			tree.seek(firstDimension, position + 0.5);
		}
		var edited = started.elapsed();
		check(tree.validate() == null, "timed tree stays valid");
		println("sum tree " + count + " items: build " + (built * 1000.0).round() + " ms, " + edits
			+ " edits+seeks " + (edited * 1000.0).round() + " ms");
		return edited;
	}

	static function scaling():Void {
		timeEdits(2500, 2000);
		var small = timeEdits(2500, 2000);
		var large = timeEdits(250000, 2000);
		check(large < small * 25.0 + 0.08, "edit cost scales logarithmically: " + small + " vs " + large);
	}

	public static function run():Void {
		randomOperations();
		fuzzTenThousandOps();
		persistence();
		boundaries();
		scaling();
		println("PASS SumTree persistent snapshots, 10,500+ fuzz ops, seeks, and 250k-item scaling");
	}
}
