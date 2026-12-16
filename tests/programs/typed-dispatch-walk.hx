// A generic interface's method is called through a typed dispatcher that IR generation names before the dispatcher exists:
// the entry loop of an `ObjectMap` reads each value with `IMap.get` (`MapKeyValueIterator.next`), which nothing else calls.
// The prune keeps `ObjectMap.get` for that call, or the plain build's dispatcher has no entry for the map.
class Key {
	public final n:Int;

	public function new(n:Int)
		this.n = n;
}

function main():Int {
	var map = new haxe.ds.ObjectMap<Key, Int>();
	map.set(new Key(40), 2);
	var total = 0;
	for (key => value in map)
		total += key.n + value;
	return total;
}
