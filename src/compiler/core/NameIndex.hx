package compiler.core;

import std.Hashing;

/**
 * The numbers of names, by name, for a table that holds the names by number: one Int per slot, where a `Map<String, Int>` holds each
 * name, number and hash again. A slot has the number plus 1 and, above it, eight bits of the name's hash, so nearly every other name
 * is passed over without reading it.
 */
abstract class NameIndex {
	static inline final NUMBER_BITS = 24;
	static inline final NUMBER_MASK = (1 << NUMBER_BITS) - 1;
	static inline final FIRST_SLOTS = 16;

	final slots = new IntColumn();
	var count = 0;

	public function new()
		slots.resize(FIRST_SLOTS);

	/** The name `number` was given to. */
	abstract function text(number:Int):String;

	static inline function hashOf(name:String):Int {
		var mixed = Hashing.hash(name) * -1640531535;
		return mixed ^ (mixed >>> 16);
	}

	/** The number of `name`, or -1. */
	public function find(name:String):Int {
		var hash = hashOf(name), mask = slots.length - 1, at = hash & mask, tag = hash >>> NUMBER_BITS;
		while (true) {
			var slot = slots[at];
			if (slot == 0)
				return -1;
			if (slot >>> NUMBER_BITS == tag) {
				var number = (slot & NUMBER_MASK) - 1;
				if (text(number) == name)
					return number;
			}
			at = at + 1 & mask;
		}
	}

	/** Adds `name`, which has no number yet, as `number`. */
	public function add(name:String, number:Int):Void {
		if (number < 0 || number >= NUMBER_MASK)
			throw new InternalError('A name cannot be numbered $number');
		if ((count + 1) * 3 > slots.length * 2) {
			var held = slots.copy(), size = held.length;
			slots.resize(0);
			slots.resize(size << 1);
			for (index in 0...size) {
				var slot = held[index];
				if (slot != 0)
					put(slot, hashOf(text((slot & NUMBER_MASK) - 1)));
			}
			held.release();
		}
		var hash = hashOf(name);
		put(hash & ~NUMBER_MASK | number + 1, hash);
		count++;
	}

	function put(slot:Int, hash:Int):Void {
		var mask = slots.length - 1, at = hash & mask;
		while (slots[at] != 0)
			at = at + 1 & mask;
		slots[at] = slot;
	}

	/** Moves the slots out of the heap (`ColdArena`), when a waiting server does so. */
	public function keepCold():Void
		slots.keepCold();
}
