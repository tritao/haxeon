import std.memory.Collector;

class IncrementalCell {
	public var next:IncrementalCell;
	public var value:Int;

	public function new(value:Int, next:IncrementalCell) {
		this.value = value;
		this.next = next;
	}
}

function main():Int {
	if (!Collector.canCollectIncrementally())
		return 42;
	// A budget out of range is refused, not ignored.
	var refused = try {
		Collector.collectIncrementally(0.0);
		false;
	} catch (_:Dynamic) true;
	if (!refused)
		return 10;
	Collector.setAutomatic(false);
	Collector.beginFrame(0.0);
	if (Collector.frameSecondsLeft() != 0.0 || Collector.collectIncrementally(0.001) || Collector.isMarking())
		return 5;
	Collector.endFrame();
	if (Collector.frameSecondsLeft() != Math.POSITIVE_INFINITY)
		return 6;
	var head:IncrementalCell = null;
	for (i in 0...100000)
		head = new IncrementalCell(i, head);
	var before = Collector.collections();
	if (Collector.collectIncrementally(1e-9) || !Collector.isMarking())
		return 1;
	var finished = false;
	for (slice in 0...10000) {
		// Exercise generated allocations and reference stores while a cycle is pending.
		for (i in 0...32)
			head = new IncrementalCell(1, head);
		if (Collector.collectIncrementally(0.001)) {
			finished = true;
			break;
		}
	}
	if (!finished)
		return 2;
	if (Collector.isReclaiming())
		return 7;
	if (Collector.isMarking())
		return 8;
	if (Collector.collections() != before + 1)
		return 9;
	var count = 0;
	var cursor = head;
	while (cursor != null) {
		count++;
		cursor = cursor.next;
	}
	if (count <= 100000 || head.value != 1)
		return 3;
	Collector.collectIncrementally(1e-9);
	Collector.collectFully();
	if (Collector.isMarking() || head.value != 1)
		return 4;
	Collector.setAutomatic(true);
	return 42;
}
