// std.memory.Collector reports HashLink's counters: bytes and allocations grow as a program allocates.
import std.memory.Collector;

function main():Int {
	var before = Collector.allocatedBytes(), allocations = Collector.allocations();
	var keep = [for (i in 0...1000) 'x$i'];
	var after = Collector.allocatedBytes();
	return keep.length == 1000 && after > before
		&& Collector.allocations() > allocations && Collector.heapBytes() > 0 ? 42 : 1;
}
