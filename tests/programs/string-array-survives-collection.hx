// An Array<String> is scanned by the collector: strings held only by its elements survive full collections. An array
// made at its final size, as a literal or a copy is, keeps its first block, so that block must be scanned too.

function collect():Void {
	#if !wasmgc
	std.memory.Collector.collectFully();
	#end
}

function made(seed:Int):Array<String>
	return ["a-" + seed, "b-" + seed, "c-" + seed];

function main():Int {
	var kept:Array<Array<String>> = [];
	for (seed in 1000...1300)
		kept.push(seed % 2 == 0 ? made(seed) : made(seed).copy());
	collect();
	// Allocate strings of the same size over the freed space, so one the collector dropped would be overwritten.
	var filler = [for (index in 5000...8000) "z-" + index];
	collect();
	for (index in 0...kept.length) {
		var seed = 1000 + index, names = kept[index];
		if (names[0] != "a-" + seed || names[1] != "b-" + seed || names[2] != "c-" + seed)
			return 1;
	}
	return filler[2999] == "z-7999" ? 42 : 2;
}
