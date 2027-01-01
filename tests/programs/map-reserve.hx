class KeyObj {
	public final id:Int;

	public function new(id:Int)
		this.id = id;
}

function reserveGeneric<K, V>(map:Map<K, V>, expected:Int):Void
	map.reserve(expected);

function main():Int {
	// String-keyed HashMap: reserve before populate, negative/small/shrink hints, reserve after populate.
	var byName:Map<String, Int> = [];
	byName.reserve(-5);
	byName.reserve(0);
	byName.reserve(2);
	byName.reserve(64);
	if (byName.size() != 0)
		return 1;
	for (i in 0...50)
		byName.set('k$i', i * 3);
	byName.reserve(4);
	byName.reserve(256);
	if (byName.size() != 50)
		return 2;
	for (i in 0...50) {
		if (!byName.exists('k$i') || byName.get('k$i') != i * 3)
			return 3;
	}
	var order = 0;
	for (k in byName.keys()) {
		if (k != 'k$order')
			return 4;
		order++;
	}

	// Int-keyed HashMap via generic helper.
	var byInt:Map<Int, String> = [];
	reserveGeneric(byInt, 40);
	for (i in 0...40)
		byInt.set(i, 'v$i');
	if (byInt.size() != 40 || byInt.get(0) != "v0" || byInt.get(39) != "v39")
		return 5;

	// Object-keyed ObjectMap: reserve before and after entries.
	var byObj:Map<KeyObj, Int> = [];
	byObj.reserve(-1);
	byObj.reserve(0);
	byObj.reserve(32);
	if (byObj.size() != 0)
		return 6;
	var objs = [for (i in 0...25) new KeyObj(i)];
	for (i in 0...objs.length)
		byObj.set(objs[i], i + 100);
	byObj.reserve(2);
	byObj.reserve(128);
	if (byObj.size() != 25)
		return 7;
	for (i in 0...objs.length) {
		if (!byObj.exists(objs[i]) || byObj.get(objs[i]) != i + 100)
			return 8;
	}

	// Remove after reserve still behaves identically.
	byName.remove("k0");
	if (byName.exists("k0") || byName.size() != 49)
		return 9;
	byObj.remove(objs[0]);
	if (byObj.exists(objs[0]) || byObj.size() != 24)
		return 10;

	return 42;
}
