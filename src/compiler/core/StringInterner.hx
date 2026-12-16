package compiler.core;

/**
 * Append-only string ids for a single encoding. The index stores one-based offsets into
 * the output table, so neither the keys nor the ids need a second growing array.
 * Readers may look up existing ids concurrently between writes.
 */
@:nullSafety(Strict)
class StringInterner {
	public final names:Array<String> = [];
	var slots:Array<Int> = [];

	public function new() {}

	static inline function hash(name:String):Int {
		#if haxeon
		var h = haxeon.Hashing.hash(name);
		#else
		var h = 0;
		for (i in 0...name.length)
			h = h * 31 + StringTools.fastCodeAt(name, i);
		#end
		return h ^ (h >>> 16);
	}

	inline function slot(name:String):Int {
		var mask = slots.length - 1, at = hash(name) & mask;
		while (slots[at] != 0 && names[slots[at] - 1] != name)
			at = (at + 1) & mask;
		return at;
	}

	public function find(name:String):Int
		return slots.length == 0 ? -1 : slots[slot(name)] - 1;

	public function intern(name:String):Int {
		if (slots.length == 0)
			slots.resize(8, 0);
		var at = slot(name);
		if (slots[at] != 0)
			return slots[at] - 1;
		if (names.length * 2 == slots.length) {
			var capacity = slots.length * 2;
			slots = [];
			slots.resize(capacity, 0);
			for (i in 0...names.length)
				slots[slot(names[i])] = i + 1;
			at = slot(name);
		}
		var id = names.length;
		names.push(name);
		slots[at] = id + 1;
		return id;
	}
}
