import runtime.NumberText;
import std.memory.Collector;
import std.process.Environment;

class Cell {
	public var next:Null<Cell> = null;
	public var value:Int;

	public function new(value:Int) {
		this.value = value;
	}
}

function main():Int {
	// A tiny live set that churns through a lot of garbage must not be re-marked every few megabytes: a major
	// collection waits for a minimum amount of allocation as well as a fraction of the heap.
	var live = new Cell(1);
	var collectionsBefore = Collector.collections();
	var allocatedBefore = Collector.allocatedBytes();
	for (round in 0...64) {
		var head:Null<Cell> = null;
		for (i in 0...100000) {
			var cell = new Cell(i);
			cell.next = head;
			head = cell;
		}
	}
	var collections = std.Int64.toFloat(Collector.collections() - collectionsBefore);
	var allocated = std.Int64.toFloat(Collector.allocatedBytes() - allocatedBefore);
	if (live.value != 1)
		return 1;
	// The loop really allocated.
	if (allocated < 100000000)
		return 2;
	// A smaller configured floor deliberately permits more collections. Keep
	// checking pacing against that floor rather than the default-floor budget.
	var limit = 60.0;
	var configured = Environment.variable("HL_GC_MIN_TRIGGER");
	if (configured != null) {
		var minimum = NumberText.parseIntPrefix(configured);
		if (minimum != null && minimum > 0)
			limit = Math.max(limit, allocated / minimum + 1.0);
	}
	if (collections > limit)
		return 3;
	return 42;
}
