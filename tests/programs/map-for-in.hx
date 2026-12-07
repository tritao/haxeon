class Item {
	public var value:Int;

	public function new(value:Int) {
		this.value = value;
	}
}

/** A key compared by value, so that a map over it is a `HashMap`. */
struct Cell implements Hashable {
	public final number:Int;

	public function new(number:Int) this.number = number;

	public function equals(other:Cell):Bool return number == other.number;

	public function hash():Int return number;
}

function main():Int {
	var values = new Map<String, Item>();
	values["one"] = new Item(10);
	values["two"] = new Item(32);
	var total = 0;
	for (item in values)
		total = total + item.value;

	var indexed = new Map<Int, Int>();
	indexed[3] = 4;
	indexed[5] = 6;
	for (indexValue in indexed)
		total = total + indexValue;
	var broken = changedDuringLoop();
	if (broken != 0)
		return 100 + broken;
	var diverged = modelCheck();
	return diverged == 0 ? total : 120 + diverged;
}

/** A pseudo-random sequence: one seed gives the same operations on every target. */
class Replay {
	var state:Int;

	public function new(seed:Int) state = seed;

	/** The next number from 0 below `bound`. */
	public function below(bound:Int):Int {
		state = (state * 1103515245 + 12345) & 0x7fffffff;
		return (state >> 8) % bound;
	}
}

/**
 * Random changes made while a loop walks `map`, against the model of ADR 0029: the loop visits, in order, the keys the
 * map had when it began, except those removed since, each with its value at the visit, and a clear ends it. `key` makes
 * the key numbered `n`, and `number` gives a key's number back.
 */
function walkMatchesModel<K>(map:Map<K, Int>, key:Int->K, number:K->Int, seed:Int):Bool {
	var replay = new Replay(seed);
	for (_ in 0...replay.below(60)) {
		var n = replay.below(48);
		if (replay.below(3) == 0)
			map.remove(key(n));
		else
			map[key(n)] = n;
	}
	var snapshot = [for (k in map.keyArray()) number(k)], removed = new Map<Int, Bool>(), next = 0, cleared = false;
	for (k => value in map) {
		if (cleared)
			return false;
		while (next < snapshot.length && removed.exists(snapshot[next]))
			next++;
		if (next >= snapshot.length || snapshot[next] != number(k) || map[k] != value)
			return false;
		next++;
		for (_ in 0...replay.below(6)) {
			var n = replay.below(48), choice = replay.below(100);
			if (choice < 15) {
				if (map.exists(key(n)))
					map[key(n)] = n + 1000;
			} else if (choice < 60) {
				if (map.remove(key(n)))
					removed[n] = true;
			} else if (choice < 99) {
				// A key added is new, even one removed before: the loop does not visit it.
				if (!map.exists(key(n)))
					removed[n] = true;
				map[key(n)] = n;
			} else {
				map.clear();
				cleared = true;
			}
		}
	}
	if (cleared)
		return true;
	while (next < snapshot.length && removed.exists(snapshot[next]))
		next++;
	return next == snapshot.length;
}

/** The model check over each kind of map (ADR 0029): 0 when every seed matches, otherwise the kind that diverged. */
function modelCheck():Int {
	var names = [for (n in 0...48) 'key$n'], items = [for (n in 0...48) new Item(n)];
	for (seed in 1...200) {
		if (!walkMatchesModel(new Map<Int, Int>(), n -> n, k -> k, seed))
			return 1;
		if (!walkMatchesModel(new Map<String, Int>(), n -> names[n], k -> names.indexOf(k), seed))
			return 2;
		if (!walkMatchesModel(new Map<Cell, Int>(), n -> new Cell(n), k -> k.number, seed))
			return 3;
		if (!walkMatchesModel(new Map<Item, Int>(), n -> items[n], k -> k.value, seed))
			return 4;
	}
	return 0;
}

/** A map of the keys `from` until `to`, each mapped to itself. */
function counted(from:Int, to:Int):Map<Int, Int> {
	var map = new Map<Int, Int>();
	for (key in from...to)
		map[key] = key;
	return map;
}

/**
 * The rules of a loop that changes the map it walks (ADR 0029): 0 when every one holds, otherwise the number of the
 * first that does not.
 */
function changedDuringLoop():Int {
	// Removing what matches, the current key included.
	var matches = counted(0, 10), visited = 0;
	for (key in matches.keys()) {
		visited++;
		if (key % 2 == 1)
			matches.remove(key);
	}
	if (visited != 10 || [for (key in matches.keys()) key].join(",") != "0,2,4,6,8")
		return 1;

	// A key removed before the loop reaches it is skipped.
	var ahead = counted(1, 6), seen:Array<Int> = [];
	for (key in ahead.keys()) {
		seen.push(key);
		if (key == 1)
			ahead.remove(3);
	}
	if (seen.join(",") != "1,2,4,5")
		return 2;

	// A key added is not visited, and the loop ends.
	var names = ["a" => 1, "b" => 2, "c" => 3], named:Array<String> = [];
	for (name in names.keys()) {
		named.push(name);
		names[name + "x"] = 0;
	}
	if (named.join(",") != "a,b,c" || names.size() != 6)
		return 3;

	// Removals then additions that compact the entries under the loop: it goes on where it was.
	var compacted = counted(0, 100), order:Array<Int> = [];
	for (key in compacted.keys()) {
		order.push(key);
		if (key == 0) {
			for (removed in 1...90)
				compacted.remove(removed);
			for (added in 1000...1300)
				compacted[added] = added;
		}
	}
	if (order.join(",") != "0,90,91,92,93,94,95,96,97,98,99")
		return 4;

	// A clear ends the loop.
	var cleared = counted(1, 6), beforeClear = 0;
	for (key in cleared.keys()) {
		beforeClear++;
		if (key == 2)
			cleared.clear();
	}
	if (beforeClear != 2)
		return 5;

	// A value set ahead of the loop is the value it sees.
	var updated = counted(1, 4), values:Array<Int> = [];
	for (key => value in updated) {
		if (key == 1)
			updated[3] = 30;
		values.push(value);
	}
	if (values.join(",") != "1,2,30")
		return 6;

	// Loops nested over one map, and a loop after one left by `break`.
	var nested = counted(0, 3), pairs = 0;
	for (_ in nested.keys())
		for (_ in nested.keys())
			pairs++;
	for (key in nested.keys())
		if (key == 1)
			break;
	var after = 0;
	for (value in nested)
		after += value;
	if (pairs != 9 || after != 3)
		return 7;

	// The last entry removed, then a key added: the new key lands after the loop's end.
	var tail = counted(1, 4), tailSeen:Array<Int> = [];
	for (key in tail.keys()) {
		tailSeen.push(key);
		if (key == 1) {
			tail.remove(3);
			tail[4] = 4;
		}
	}
	if (tailSeen.join(",") != "1,2")
		return 8;

	// A comprehension walks the same way.
	var comprehended = counted(0, 3),
		doubled = [for (key in comprehended.keys()) {
			comprehended[key + 10] = key;
			key * 2;
		}];
	if (doubled.join(",") != "0,2,4")
		return 9;

	// Object keys, kept by identity.
	var first = new Item(1), second = new Item(2), third = new Item(3);
	var objects = new Map<Item, Int>();
	objects[first] = 1;
	objects[second] = 2;
	objects[third] = 3;
	var objectSum = 0;
	for (item => value in objects) {
		objectSum += value;
		if (item == first) {
			objects.remove(second);
			objects[new Item(4)] = 4;
		}
	}
	if (objectSum != 4)
		return 10;

	// A map over keys compared by value, compacted mid-loop.
	var cells = new Map<Cell, Int>(), cellsSeen:Array<Int> = [];
	for (number in 0...10)
		cells[new Cell(number)] = number;
	for (cell => number in cells) {
		cellsSeen.push(number);
		if (cell.number == 0) {
			for (removed in 1...9)
				cells.remove(new Cell(removed));
			for (added in 90...100)
				cells[new Cell(added)] = added;
		}
	}
	if (cellsSeen.join(",") != "0,9" || cells.size() != 12)
		return 11;

	// And cleared mid-loop.
	var clearedSeen = 0;
	for (cell in cells.keys()) {
		clearedSeen++;
		cells.clear();
		cells[new Cell(cell.number + 1000)] = 0;
	}
	if (clearedSeen != 1 || cells.size() != 1)
		return 12;
	return 0;
}
