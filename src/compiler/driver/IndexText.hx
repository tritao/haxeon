package compiler.driver;

import std.bytes.Bytes;

/**
 * A session writes the function map on each module rebuild. Keep its encoded bytes while the entries stay the same.
 * Published index maps are immutable, so the session can keep the last map and recognize it by identity.
 */
class IndexText {
	var last:Null<Map<String, Int>> = null;
	var lastCount = 0;
	var encoded = Bytes.alloc(0);

	public function new() {}

	/** `make(indices)`, or the read-only bytes made last when `indices` has the same entries as the map it was made from. */
	public function of(indices:Map<String, Int>, make:(Map<String, Int>) -> Bytes):Bytes {
		var previous = last;
		if (indices == previous)
			return encoded;
		var count = 0, same = previous != null;
		for (name => index in indices) {
			count++;
			if (same && previous != null && previous.get(name) != index)
				same = false;
		}
		if (!same || count != lastCount)
			encoded = make(indices);
		last = indices;
		lastCount = count;
		return encoded;
	}

	/** Moves the bytes out of the heap (`ColdArena`). */
	public function keepCold():Void
		encoded = compiler.core.ColdArena.copied(encoded);

	public function entryCount():Int
		return lastCount;

	public function retainedBytes():Int
		return encoded.length + lastCount * 32;
}
