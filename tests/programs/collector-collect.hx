import std.memory.Collector;

// Collecting on request, where a collector can be asked to: each collection is counted, on HashLink and on wasm32.
function main():Int {
	var start = Collector.collections();
	Collector.collectFully();
	var full = Collector.collections();
	if (full - start != 1)
		return 1;
	Collector.collect();
	if (Collector.collections() - full < 1)
		return 2;
	return 42;
}
