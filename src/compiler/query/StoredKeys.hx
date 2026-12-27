package compiler.query;

import compiler.core.InternalError;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.QueryStoreFormat.QueryStoreFormat;

/**
 * What the key table of a kind in the store's last segment lacks of the kind's own: a table that gives each key a slot for as long
 * as the store lasts, which a segment after the first writes as the slots that hold another key now, or none, and the slots given
 * since. The kind notes each slot it gives again or takes back (`note`), and a load ends by comparing the two tables (`follow`).
 */
class StoredKeys {
	/** How many slots the last segment's table has; -1 when the next segment writes the table whole. */
	var slots = -1;

	final changed:Array<Int> = [];

	public function new() {}

	/** Notes that `slot` was given to another key or to none. */
	public inline function note(slot:Int):Void
		if (slot < slots)
			changed.push(slot);

	/** The next segment writes the table whole: the kind forgot its keys. */
	public function forget():Void {
		slots = -1;
		changed.truncate(0);
	}

	/** A segment now holds the table, of `given` slots. */
	public function wrote(given:Int):Void {
		slots = given;
		changed.truncate(0);
	}

	/**
	 * Compares the last segment's table, `stored`, by its slots the slot each key has in this process, with this process's of `given`
	 * slots, where `held` is negative for a slot without a key.
	 */
	public function follow(stored:Array<Int>, held:Array<Int>, given:Int):Void {
		wrote(stored.length < given ? stored.length : given);
		for (slot in 0...slots)
			if (stored[slot] != (held[slot] < 0 ? -1 : slot))
				changed.push(slot);
	}

	/**
	 * Writes a table of `given` slots as what changed, `write` writing one slot: 0, or 1 and its key. Gives false, writing nothing,
	 * when no segment holds a table to change.
	 */
	public function writeChanges(output:QueryStoreWriter, given:Int, write:(Int) -> Void):Bool {
		if (slots < 0)
			return false;
		var kept = slots < given ? slots : given, named = [for (slot in changed) if (slot < kept) slot];
		output.int(QueryStoreFormat.KEYS_CHANGED);
		output.int(given);
		output.int(kept);
		output.int(named.length);
		for (slot in named) {
			output.int(slot);
			write(slot);
		}
		for (slot in kept...given)
			write(slot);
		wrote(given);
		return true;
	}

	/**
	 * Reads what `writeChanges` wrote after the count of slots, `count`, over `before`, the table of the segment before, and gives
	 * this segment's. `read` reads a key and gives its slot in this process, -1 for one it lacks. `before` stays as it is: the reads
	 * of its segment's memos are found in it.
	 */
	public static function readChanges(input:QueryStoreReader, before:Array<Int>, count:Int,
			read:() -> Int):Array<Int> {
		var kept = input.int(), named = input.count();
		if (kept < 0 || kept > count || kept > before.length)
			throw new InternalError("a query store segment follows other keys");
		if (named == 0 && count == before.length && kept == count)
			return before;
		var after = before.slice(0, kept);
		for (_ in 0...named) {
			var slot = input.int();
			if (slot < 0 || slot >= kept)
				throw new InternalError("invalid slot in query store");
			after[slot] = input.flag() ? read() : -1;
		}
		for (_ in kept...count)
			after.push(input.flag() ? read() : -1);
		return after;
	}
}
