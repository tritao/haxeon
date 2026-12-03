import std.memory.Collector;

function main():Int {
	var failures = 0;
	if (Collector.triggerFraction() < 0.19 || Collector.triggerFraction() > 0.21)
		failures += 1;
	Collector.setTriggerFraction(0.5);
	if (Collector.triggerFraction() < 0.49 || Collector.triggerFraction() > 0.51)
		failures += 2;
	Collector.setTriggerFraction(100.0);
	if (Collector.triggerFraction() > 4.01)
		failures += 4;
	Collector.setTriggerFraction(0.2);
	var before = Collector.collections();
	Collector.setAutomatic(false);
	var keep:Array<Array<Int>> = [];
	for (i in 0...20000)
		keep.push([i, i, i, i, i, i, i, i]);
	if (Collector.collections() != before)
		failures += 8;
	Collector.setAutomatic(true);
	Collector.collectFully();
	if (Collector.collections() <= before)
		failures += 16;
	if (Collector.lastPauseSeconds() <= 0.0)
		failures += 32;
	if (Collector.longestPauseSeconds() < Collector.lastPauseSeconds())
		failures += 64;
	if (Collector.heapBytes() <= 0)
		failures += 128;
	var since = Collector.allocatedBytesSinceCollection();
	var extra:Array<Int> = [0, 1, 2, 3, 4, 5, 6, 7];
	if (extra.length != 8 || Collector.allocatedBytesSinceCollection() <= since)
		failures += 256;
	// The trigger is never below its floor.
	var minimum = Collector.minimumTriggerBytes(), floor = 64 * 1024 * 1024;
	Collector.setMinimumTriggerBytes(floor);
	if (Collector.minimumTriggerBytes() != floor || Collector.triggerBytes() < floor)
		failures += 512;
	Collector.setMinimumTriggerBytes(minimum);
	return failures == 0 ? 42 : failures;
}
