// Map<Int, String> and Map<String, Int/Null<Int>>: get, set, exists, remove, overwrite, null values, copy, clear and iterators.
class Main {
	static function compareStrings(a:String, b:String):Int
		return a < b ? -1 : (a > b ? 1 : 0);

	static function sortedKeys<K>(iter:Iterator<K>):String {
		var parts = [for (k in iter) Std.string(k)];
		parts.sort(compareStrings);
		return parts.join(",");
	}

	static function sortedPairs<K, V>(map:Map<K, V>):String {
		var parts = [for (k => v in map) Std.string(k) + "=" + Std.string(v)];
		parts.sort(compareStrings);
		return parts.join(",");
	}

	static function main():Void {
		var ints:Map<Int, String> = [];
		ints.set(0, "zero");
		ints.set(-5, "neg");
		ints[42] = "answer";
		Sys.println(ints.exists(0) + " " + ints.exists(-5) + " " + ints.exists(7));
		Sys.println(ints.get(0) + " " + ints[-5] + " " + (ints.get(7) == null));

		// Overwrite existing key.
		ints.set(0, "ZERO");
		Sys.println(ints.get(0) + " | " + sortedPairs(ints));

		// Copy independence.
		var copy = ints.copy();
		copy.set(99, "extra");
		copy.remove(-5);
		Sys.println(sortedPairs(ints) + " || " + sortedPairs(copy));

		// Remove hit, second remove miss, re-insert.
		Sys.println(ints.remove(-5) + " " + ints.remove(-5) + " " + ints.exists(-5) + " " + (ints.get(-5) == null));
		ints.set(-5, "back");
		Sys.println(sortedKeys(ints.keys()));

		// Values iterator.
		var vals = [for (v in ints) v];
		vals.sort(compareStrings);
		Sys.println(vals.join(","));

		// Clear and reuse.
		ints.clear();
		Sys.println(ints.exists(0) + " " + sortedKeys(ints.keys()));
		ints.set(1, "one");
		Sys.println(sortedPairs(ints));

		// StringMap with empty key, overwrite and null value presence.
		var strings:Map<String, Null<Int>> = ["" => 0, "a" => 1, "b" => null];
		Sys.println(strings.exists("") + " " + strings.exists("b") + " " + (strings.get("b") == null) + " "
			+ strings.exists("missing"));
		strings["a"] = null;
		Sys.println(strings.exists("a") + " " + (strings.get("a") == null));
		Sys.println(strings.remove("b") + " " + strings.exists("b"));
		Sys.println(sortedPairs(strings));
	}
}
