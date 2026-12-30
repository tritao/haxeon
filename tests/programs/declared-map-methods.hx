// The native Map methods typed through their declarations (ADR 0020): methods read as values, named arguments, and
// arguments converted to the map's key and value types.
class Main {
	static function apply(set:(String, Int) -> Void, entries:Array<String>):Void
		for (index in 0...entries.length)
			set(entries[index], index);

	static function main():Int {
		var scores:Map<String, Int> = [];
		scores.set("a", 1);
		scores.set(key: "b", value: 2);
		if (scores.get("a") != 1 || scores.get(key: "b") != 2 || !scores.exists("a") || scores.size() != 2)
			return 1;
		// A method read as a value is bound to its map.
		var lookup = scores.get, put = scores.set;
		put("c", 3);
		if (lookup("c") != 3 || lookup("missing") != null)
			return 2;
		apply(scores.set, ["x", "y"]);
		if (scores.get("y") != 1 || scores.size() != 5)
			return 3;
		// Arguments convert to the map's value type.
		var weights:Map<String, Float> = [];
		weights.set("w", 4);
		if (weights.get("w") != 4.0)
			return 4;
		var copy = scores.copy();
		if (!copy.remove("a") || copy.exists("a") || !scores.exists("a"))
			return 5;
		var total = 0;
		for (value in scores.values())
			total += value;
		for (key in scores.keys())
			total += key.byteLength();
		if (total != 1 + 2 + 3 + 0 + 1 + 5)
			return 6;
		var single:Map<String, Int> = ["only" => 7];
		if (single.toString() != "[only => 7]")
			return 7;
		copy.clear();
		if (copy.size() != 0)
			return 8;
		return 42;
	}
}
