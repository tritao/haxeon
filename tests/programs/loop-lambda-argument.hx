function apply(f:Map<String, Int>->Void, m:Map<String, Int>):Void
	f(m);

// A loop is a function body where a value is expected, as in Haxe: a body that is not a block ends where the surrounding
// expression does, so a loop-bodied lambda can be one argument among others.
function main():Int {
	var m = new Map<String, Int>(), count = 0;
	apply(files -> for (k => v in ["a" => 1, "b" => 2]) files.set(k, v), m);
	apply(files -> while (count < 3) count++, m);
	apply(files -> do count++ while (count < 5), m);
	apply(files -> if (count == 5) for (k in files.keys()) count += files.get(k), m);
	for (k in m.keys())
		count += 10;
	return m.get("a") == 1 && m.get("b") == 2 && count == 28 ? 42 : count;
}
