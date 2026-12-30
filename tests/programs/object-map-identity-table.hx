import runtime.ObjectMap;
import std.bytes.Bytes;

interface Named {
	function name():String;
}

class Key implements Named {
	public final id:Int;

	public function new(id:Int)
		this.id = id;

	public function name():String
		return 'k$id';
}

/** The identity-hashed table behind `ObjectMap`: growth, tombstones, compaction under a loop, scalar values, copies. */
function main():Int {
	var keys = [for (index in 0...1000) new Key(index)];
	var ints = new ObjectMap<Key, Int>();
	for (key in keys)
		ints.set(key, key.id * 2);
	if (ints.size() != 1000)
		return 1;
	for (key in keys)
		if (ints.get(key) != key.id * 2)
			return 2;
	// An equal key is a different key.
	if (ints.exists(new Key(5)) || ints.get(new Key(5)) != null)
		return 3;
	var index = 0;
	while (index < 1000) {
		if (!ints.remove(keys[index]))
			return 4;
		index += 2;
	}
	if (ints.size() != 500 || ints.exists(keys[0]) || !ints.exists(keys[1]))
		return 5;
	// The keys stay in insertion order.
	var order = ints.keyArray();
	if (order.length != 500 || order[0] != keys[1] || order[499] != keys[999])
		return 6;
	// A loop that removes and re-adds keys: the re-adds compact the tombstones while the loop walks.
	var visited = 0;
	for (key => value in ints) {
		visited++;
		if (value != key.id * 2)
			return 7;
		ints.remove(key);
		ints.set(keys[key.id - 1], -1);
	}
	if (visited != 500 || ints.size() != 500)
		return 8;
	for (key in keys)
		if (ints.exists(key) != (key.id % 2 == 0))
			return 9;

	// Interface keys, Float and Bool values unboxed, object values.
	var named = new ObjectMap<Named, Float>(), flags = new ObjectMap<Key, Bool>(), objects = new ObjectMap<Key, Key>();
	for (key in keys) {
		named.set(key, key.id + 0.5);
		flags.set(key, key.id % 3 == 0);
		objects.set(key, keys[999 - key.id]);
	}
	var view:Named = keys[10];
	if (named.get(view) != 10.5 || flags.get(keys[9]) != true || flags.get(keys[10]) != false)
		return 10;
	var firstObject = objects.get(keys[0]);
	if (firstObject == null || firstObject.id != 999)
		return 11;

	// A copy is its own table.
	var copy = ints.copy();
	copy.remove(keys[0]);
	if (!ints.exists(keys[0]) || copy.exists(keys[0]) || copy.size() != ints.size() - 1)
		return 12;

	// A loop over an `ObjectMap` walks the keys it had when it began (Haxe's `keyValueIterator`), each value read when
	// reached: after a clear, every key is still visited, with no value.
	var seen = 0, valued = 0;
	for (key => value in objects) {
		seen++;
		if (value != null)
			valued++;
		objects.clear();
	}
	if (seen != 1000 || valued != 1 || objects.size() != 0 || objects.exists(keys[0]))
		return 13;
	flags.clear();
	flags.set(keys[1], true);
	if (flags.get(keys[1]) != true || flags.toString() != "[" + keys[1] + " => true]")
		return 14;

	// A null key is a key.
	var nullable = new ObjectMap<Null<Key>, Int>();
	nullable.set(null, 3);
	nullable.set(keys[0], 4);
	if (nullable.get(null) != 3 || !nullable.remove(null) || nullable.exists(null) || nullable.get(keys[0]) != 4)
		return 15;

	// Bytes are no object on HashLink: passed as Dynamic, a key is boxed anew each time, and is still found by identity.
	var blocks = [for (index in 0...100) Bytes.alloc(8 + index)];
	var byBytes = new ObjectMap<Bytes, Int>();
	for (index in 0...blocks.length)
		byBytes.set(blocks[index], index);
	byBytes.set(blocks[3], 300);
	if (byBytes.size() != 100 || byBytes.get(blocks[3]) != 300 || byBytes.get(blocks[99]) != 99
		|| byBytes.exists(Bytes.alloc(8)))
		return 18;

	// `Map` with an object key is an `ObjectMap`.
	var map:Map<Key, Int> = [];
	for (key in keys)
		map[key] = key.id;
	var total = 0;
	for (value in map)
		total += value;
	if (total != 499500 || map.get(new Key(1)) != null)
		return 16;
	// A `Map` loop walks the entries in place (ADR 0029): a clear ends it.
	var walked = 0;
	for (key => _ in map) {
		walked++;
		map.clear();
	}
	return walked == 1 && map.size() == 0 ? 42 : 17;
}
