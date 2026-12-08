import std.text.Numbers;

// Parsing a number allocates nothing: it reads its text in place, and its error is an inline value. HashLink counts the
// allocations; the parsing itself is std-text's, on every target.

/** Whether parsing `ints` in base 16 and `floats`, numbers and not, allocates nothing. */
function parsesInPlace(ints:Array<String>, floats:Array<String>):Bool {
	std.memory.Collector.startCensus(0);
	var before = std.memory.Collector.allocatedBytes(), sum = 0.0;
	for (index in 0...ints.length)
		sum += Numbers.parseInt(ints[index], 16).unwrapOr(0);
	for (index in 0...floats.length)
		sum += Numbers.parseFloat(floats[index]).unwrapOr(0);
	var allocated = std.memory.Collector.allocatedBytes() - before;
	std.memory.Collector.stopCensus();
	return allocated == 0 && sum != 0;
}

function main():Int {
	if (!parsesInPlace(["12345", "-80000000", "+7fffffff", "ff", "", "-", "12g", "80000000"],
		["12345", "1.5e-3", "-.25", "Infinity", "nan", "", ".", "1e", "2.5px", "1e400"]))
		return 1;
	return 42;
}
