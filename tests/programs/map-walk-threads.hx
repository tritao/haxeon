import haxe.ds.ObjectMap;
import std.thread.Semaphore;
import std.thread.Thread;

// Threads that only read a map may loop over it at once, its first loops included: each takes the map's walk record,
// and when two take the first one together the map keeps one of them. Every loop still visits every entry once.
// The threads cross the same maps in opposite orders, none of them looped over before, so first loops meet.

class Key {
	public final number:Int;

	public function new(number:Int)
		this.number = number;
}

/** A key compared by value, so that a map over it is a `HashMap`. */
struct Cell implements Hashable {
	public final number:Int;

	public function new(number:Int) this.number = number;

	public function equals(other:Cell):Bool return number == other.number;

	public function hash():Int return number;
}

final THREADS = 8;
final ROUNDS = 200;
final MAPS = 64;
final ENTRIES = 12;

/** The sum of the entries `ENTRIES` keys give: each map holds keys 1 to `ENTRIES`, mapped to themselves. */
final EXPECTED = ENTRIES * (ENTRIES + 1) >> 1;

/** The lengths of the `String` keys, `key1` to `key12`. */
final KEY_LENGTHS = 9 * 4 + (ENTRIES - 9) * 5;

class Round {
	public final strings:Array<Map<String, Int>> = [];
	public final cells:Array<Map<Cell, Int>> = [];
	public final objects:Array<ObjectMap<Key, Int>> = [];

	public function new() {
		for (_ in 0...MAPS) {
			var byString:Map<String, Int> = [], byCell:Map<Cell, Int> = [], byObject = new ObjectMap<Key, Int>();
			for (number in 1...ENTRIES + 1) {
				byString.set("key" + number, number);
				byCell.set(new Cell(number), number);
				byObject.set(new Key(number), number);
			}
			strings.push(byString);
			cells.push(byCell);
			objects.push(byObject);
		}
	}

	/** Loops over every map, from the first or from the last; the number of loops that missed or repeated an entry. */
	public function walk(backwards:Bool):Int {
		var wrong = 0;
		for (step in 0...MAPS) {
			var index = backwards ? MAPS - 1 - step : step, sum = 0, count = 0;
			for (key => value in strings[index]) {
				sum += value + key.byteLength();
				count++;
			}
			if (sum != EXPECTED + KEY_LENGTHS || count != ENTRIES)
				wrong++;
			sum = 0;
			count = 0;
			for (cell => value in cells[index]) {
				sum += value + cell.number;
				count++;
			}
			if (sum != 2 * EXPECTED || count != ENTRIES)
				wrong++;
			sum = 0;
			count = 0;
			for (key => value in objects[index]) {
				sum += value + key.number;
				count++;
			}
			if (sum != 2 * EXPECTED || count != ENTRIES)
				wrong++;
		}
		return wrong;
	}
}

function main():Int {
	var start = new Semaphore(),
		finished = new Semaphore(),
		rounds:Array<Round> = [],
		wrong = [for (_ in 0...THREADS) 0];
	for (_ in 0...ROUNDS)
		rounds.push(new Round());
	var workers = [for (thread in 0...THREADS)
		Thread.spawn("test.walk", () -> {
			for (round in rounds) {
				start.acquire();
				wrong[thread] += round.walk(thread & 1 == 1);
				finished.release();
			}
		})];
	for (_ in 0...ROUNDS) {
		for (_ in 0...THREADS)
			start.release();
		for (_ in 0...THREADS)
			finished.acquire();
	}
	for (worker in workers)
		worker.join();
	for (count in wrong)
		if (count != 0)
			return 1;
	return 42;
}
