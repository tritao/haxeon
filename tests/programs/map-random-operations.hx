// Random sets, removes and lookups on Int and String maps, checked after every step against plain arrays. Few
// distinct keys keep probe runs long, so removals shift runs back and growth rebuilds the index often.
import runtime.NumberText;

function main():Int {
	var seed = 7;
	function next(bound:Int):Int {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		return (seed >> 8) % bound;
	}
	var ints = new Map<Int, Int>(), strings = new Map<String, Int>();
	var present = [for (_ in 0...300) false], values = [for (_ in 0...300) 0], live = 0;
	for (step in 0...40000) {
		var key = next(300), operation = next(10);
		var intKey = key * 1024 - 150000, stringKey = "k" + key;
		if (operation < 5) {
			if (!present[key])
				live++;
			present[key] = true;
			values[key] = step;
			ints.set(intKey, step);
			strings.set(stringKey, step);
		} else if (operation < 8) {
			if (ints.remove(intKey) != present[key] || strings.remove(stringKey) != present[key])
				return 1;
			if (present[key])
				live--;
			present[key] = false;
		} else if (operation == 8) {
			if (ints.get(intKey) != (present[key] ? values[key] : null)
				|| strings.get(stringKey) != (present[key] ? values[key] : null))
				return 2;
		} else if (step % 97 == 0) {
			var count = 0;
			for (k => v in ints) {
				var index = (k + 150000) >> 10;
				if (!present[index] || values[index] != v)
					return 3;
				count++;
			}
			for (k => v in strings)
				if (!present[NumberText.parseIntPrefix(k.utf8Bytes().drop(1)) ?? 0]
					|| values[NumberText.parseIntPrefix(k.utf8Bytes().drop(1)) ?? 0] != v)
					return 4;
			if (count != live)
				return 5;
		}
		if (step == 20000) {
			var copy = ints.copy();
			ints.clear();
			for (k => v in copy)
				ints.set(k, v);
		}
	}
	for (key in 0...300)
		if (ints.exists(key * 1024 - 150000) != present[key] || strings.exists("k" + key) != present[key])
			return 6;
	return 42;
}
