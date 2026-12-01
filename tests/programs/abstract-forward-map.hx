// An abstract over a Map forwards the members @:forward names to it, and its loops and index reads, as Haxe forwards them.
@:forward(get, exists, keys, iterator, keyValueIterator)
@:arrayAccess
abstract Counts(Map<String, Int>) from Map<String, Int> {}

function main():Int {
	var counts:Counts = ["a" => 1, "b" => 2, "c" => 3];
	var total = 0;
	for (count in counts)
		total += count;
	for (name => count in counts)
		if (name == "c")
			total += count;
	for (name in counts.keys())
		total += counts.get(name);
	var doubled = [for (count in counts) count * 2];
	var flipped = [for (name => count in counts) count => name];
	var none:Counts = new Map();
	return total + doubled.length + (counts.exists("b") ? counts["b"] : 0) + (flipped[3] == "c" ? 22 : 0)
		+ (none.exists("a") ? 100 : 0);
}
