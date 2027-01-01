import compiler.core.ColdArena;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import std.thread.Semaphore;
import std.thread.Thread;

/**
 * Hammers `SymbolTable`'s lookups, which take no lock, while other threads add names: enough new names to leave the flat array
 * of the first 4096 and to replace every shard's table several times while it is read.
 */
class SymbolTableConcurrencyMain {
	static inline final THREADS = 8;
	static inline final ROUNDS = 4;
	static inline final NAMES = 6000;

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw 'FAIL: $message';
	}

	/**
	 * Every thread interns every name of the round, each in its own order, so each name is added by one of them while others look
	 * it up; meanwhile each asks `known` for names others may be adding right now, and reads back names met before.
	 */
	static function hammer(names:Array<String>, thread:Int, start:Semaphore):Array<SymbolId> {
		var count = names.length,
			ids:Array<SymbolId> = [for (_ in 0...count) SymbolId.NONE],
			// Odd strides not divisible by 3 or 5 visit every name of a count with no other prime factors.
			strides = [1, 7, 11, 13, 17, 19, 23, 29],
			stride = strides[thread % strides.length];
		// Blocks rather than spins: a loop with no safepoint would keep a collection, as spawning the next thread can start, waiting.
		start.acquire();
		for (step in 0...count) {
			// Pairs of threads start together and so race to add the same names.
			var at = (step * stride + (thread >> 1) * 97) % count,
				name = names[at],
				id = SymbolTable.intern(name);
			assert(!id.isNone(), '$name was interned as NONE');
			assert(SymbolTable.nameOf(id) == name, 'nameOf of $name read "${SymbolTable.nameOf(id)}"');
			assert(SymbolTable.intern(name) == id, '$name changed its id');
			assert(SymbolTable.known(name) == id, 'known lost $name after it was interned');
			ids[at] = id;

			var other = names[(at + 1 + thread * 31) % count],
				found = SymbolTable.known(other);
			if (!found.isNone()) {
				assert(SymbolTable.nameOf(found) == other,
					'known of $other gave the id of "${SymbolTable.nameOf(found)}"');
				assert(SymbolTable.intern(other) == found, 'intern of $other disagrees with known');
			}

			var before = ids[(at + count - stride) % count];
			if (!before.isNone())
				assert(SymbolTable.intern(SymbolTable.nameOf(before)) == before, "a name met before changed its id");
		}
		return ids;
	}

	static function round(label:String):Array<String> {
		var names = [for (i in 0...NAMES) 'concurrent_${label}_$i'],
			before = SymbolTable.count(),
			start = new Semaphore(),
			threads = [
				for (thread in 0...THREADS)
					Thread.spawn('symbols-$thread', () -> hammer(names, thread, start))
			];
		for (_ in 0...THREADS)
			start.release();
		var results = [for (thread in threads) thread.join()];

		assert(SymbolTable.count() == before + NAMES,
			'round $label added ${SymbolTable.count() - before} ids for $NAMES names');
		var taken:Map<Int, String> = [];
		for (i in 0...NAMES) {
			var id = results[0][i];
			for (thread in 1...THREADS)
				assert(results[thread][i] == id, 'threads disagree on the id of ${names[i]}');
			assert(!taken.exists(id.toInt()), '${names[i]} and ${taken[id.toInt()]} share an id');
			taken[id.toInt()] = names[i];
			assert(id.toInt() >= before && id.toInt() < before + NAMES,
				'the id of ${names[i]} is not one of the dense new ids');
			assert(id.name() == names[i], '${names[i]} does not round-trip');
		}
		return names;
	}

	static function check(names:Array<String>):Void
		for (name in names) {
			var id = SymbolTable.known(name);
			assert(!id.isNone() && id.name() == name && SymbolTable.intern(name) == id, '$name was lost');
		}

	static function main():Void {
		var met:Array<String> = [];
		for (i in 0...ROUNDS)
			for (name in round('$i'))
				met.push(name);
		assert(SymbolTable.count() > 4096, "the rounds must leave the flat array");
		check(met);

		// The tables move out of the heap with no other thread running, and are then read and added to where they lie.
		var moved = ColdArena.during(".", () -> SymbolTable.keepCold());
		check(met);
		// The names' characters move too, short ones among them, so a waiting server's heap holds none.
		SymbolTable.intern("cold_ab");
		ColdArena.during(".", () -> SymbolTable.keepCold());
		if (moved != 0)
			for (name in ["cold_ab", met[0], met[met.length - 1]]) {
				var held = SymbolTable.known(name).name();
				assert(runtime.StoreNatives.holdsText(held) && held == name, '$name stayed in the heap');
			}
		for (name in round("cold"))
			met.push(name);
		check(met);
		println('PASS: SymbolTable concurrency, ${SymbolTable.count()} symbols, $moved bytes kept cold');
	}
}
