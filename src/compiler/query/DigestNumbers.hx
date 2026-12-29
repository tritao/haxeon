package compiler.query;

import compiler.core.IntColumn;

import compiler.core.WideDigest;

/**
 * Numbers kept by the 128-bit digest of what they stand for (`WideDigest`), which is not kept: an open-addressed table over flat
 * columns, so that a store gives it back as the words it wrote and no text is made for a lookup. No number is 0.
 */
class DigestNumbers {
	static inline final LANES = 4;

	/** By slot its entry plus one, or 0: a power of two of slots, at most half of them taken. */
	var slots = new IntColumn();

	/** By entry, its digest's four words and its number. */
	final lanes = new IntColumn();

	final numbers = new IntColumn();

	public function new() {}

	/** The number of `digest`, which is finished, or 0. */
	public function get(digest:WideDigest):Int {
		if (slots.length == 0)
			return 0;
		var entry = slots[slotOf(digest.first, digest.second, digest.third, digest.fourth)];
		return entry == 0 ? 0 : numbers[entry - 1];
	}

	/** Gives `digest`, which is finished, `number`. */
	public function set(digest:WideDigest, number:Int):Void
		add(digest.first, digest.second, digest.third, digest.fourth, number);

	function add(first:Int, second:Int, third:Int, fourth:Int, number:Int):Void {
		reserve(numbers.length + 1);
		var slot = slotOf(first, second, third, fourth), entry = slots[slot];
		if (entry != 0) {
			numbers[entry - 1] = number;
			return;
		}
		lanes.push(first);
		lanes.push(second);
		lanes.push(third);
		lanes.push(fourth);
		numbers.push(number);
		slots[slot] = numbers.length;
	}

	/** Moves the digests out of the heap when a waiting server does so (`compiler.core.ColdArena`). */
	public function keepCold():Void {
		slots.keepCold();
		lanes.keepCold();
		numbers.keepCold();
	}

	/** Drops the numbers `keeps` does not accept. */
	public function retain(keeps:(Int) -> Bool):Void {
		var kept = 0;
		for (entry in 0...numbers.length)
			if (keeps(numbers[entry])) {
				for (lane in 0...LANES)
					lanes[kept * LANES + lane] = lanes[entry * LANES + lane];
				numbers[kept++] = numbers[entry];
			}
		if (kept == numbers.length)
			return;
		lanes.truncate(kept * LANES);
		numbers.truncate(kept);
		slots.release();
		reserve(kept);
	}

	/** Writes the numbers above `after`, each with its digest. */
	public function write(output:QueryStore.QueryStoreWriter, after:Int):Void {
		var count = 0;
		for (number in numbers)
			if (number > after)
				count++;
		output.int(count);
		for (entry in 0...numbers.length)
			if (numbers[entry] > after) {
				output.int(numbers[entry]);
				for (lane in 0...LANES)
					output.int(lanes[entry * LANES + lane]);
			}
	}

	/** Adds the numbers `write` wrote, in place of those the same digests had. */
	public function read(input:QueryStore.QueryStoreReader):Void {
		var count = input.int();
		reserve(numbers.length + count);
		for (_ in 0...count) {
			var number = input.int(),
				first = input.int(),
				second = input.int(),
				third = input.int();
			add(first, second, third, input.int(), number);
		}
	}

	/** The slot that holds the digest, or the free one it goes in. */
	function slotOf(first:Int, second:Int, third:Int, fourth:Int):Int {
		var mask = slots.length - 1, slot = first & mask;
		while (true) {
			var entry = slots[slot];
			if (entry == 0)
				return slot;
			var at = (entry - 1) * LANES;
			if (lanes[at] == first && lanes[at + 1] == second && lanes[at + 2] == third && lanes[at + 3] == fourth)
				return slot;
			slot = (slot + 1) & mask;
		}
	}

	/** Makes room for `count` entries. */
	function reserve(count:Int):Void {
		if (count * 2 <= slots.length)
			return;
		var length = slots.length == 0 ? 64 : slots.length;
		while (length < count * 2)
			length <<= 1;
		// Emptied first: `resize` clears what it adds.
		slots.release();
		slots.reserve(length);
		slots.resize(length);
		for (entry in 0...numbers.length) {
			var at = entry * LANES;
			slots[slotOf(lanes[at], lanes[at + 1], lanes[at + 2], lanes[at + 3])] = entry + 1;
		}
	}
}
