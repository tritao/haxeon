// A map of values that are neither scalars nor value classes stores them as shared references (`RuntimeType.mapStoredValue`):
// a nullary enum's tag, a `Null<Int>` and a `Dynamic` number among them are boxes there, read back as their own type and
// through a generic function's `Map<String, T>`.
enum Shade {
	Light;
	Dark;
	Clear;
}

function present<T>(map:Map<String, T>):Int {
	var count = 0;
	for (value in map)
		if (value != null)
			count++;
	return count;
}

function main():Int {
	var shades:Map<String, Shade> = ["a" => Light, "b" => Dark];
	shades.set("c", Clear);
	if (shades.get("b") != Dark || shades.get("missing") != null)
		return 1;
	var clear = 0;
	for (shade in shades)
		if (shade == Clear)
			clear++;
	if (clear != 1 || [for (shade in shades) shade].length != 3)
		return 2;
	var counts:Map<String, Null<Int>> = ["one" => 1, "none" => null];
	if (counts.get("one") != 1 || counts.get("none") != null || !counts.exists("none"))
		return 3;
	var anything:Map<String, Dynamic> = ["n" => 5, "s" => "text", "f" => 2.5];
	if (anything.get("n") != 5 || anything.get("s") != "text" || anything.get("f") != 2.5)
		return 4;
	if (present(shades) != 3 || present(counts) != 1 || present(anything) != 3)
		return 5;
	return 42;
}
