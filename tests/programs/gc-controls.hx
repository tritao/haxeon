import std.memory.Collector;
import std.memory.CollectorMode;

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
	// Keep the allocation observable even when scalar replacement can fold extra.length.
	keep.push(extra);
	if (extra.length != 8 || Collector.allocatedBytesSinceCollection() <= since)
		failures += 256;
	// The trigger is never below its floor.
	var minimum = Collector.minimumTriggerBytes(), floor = 64 * 1024 * 1024;
	Collector.setMinimumTriggerBytes(floor);
	if (Collector.minimumTriggerBytes() != floor || Collector.triggerBytes() < floor)
		failures += 512;
	// High-level mode presets configure trigger floor, live ratio, evacuation and concurrent marking together.
	Collector.setMode(Throughput);
	if (Collector.concurrentMark() || Collector.minimumTriggerBytes() != 64 * 1024 * 1024
		|| Collector.liveTriggerRatio() < 0.99 || Collector.liveTriggerRatio() > 1.01
		|| Collector.evacuationBudget() < 0.19 || Collector.evacuationBudget() > 0.21)
		failures += 1024;
	Collector.setMode(Interactive);
	if (Collector.evacuation() || Collector.minimumTriggerBytes() != 32 * 1024 * 1024
		|| Collector.liveTriggerRatio() < 0.74 || Collector.liveTriggerRatio() > 0.76 || !Collector.concurrentMark())
		failures += 2048;
	Collector.setMode(LowMemory);
	if (Collector.concurrentMark() || Collector.minimumTriggerBytes() != 16 * 1024 * 1024
		|| Collector.liveTriggerRatio() < 0.49 || Collector.liveTriggerRatio() > 0.51
		|| Collector.evacuationBudget() < 0.29 || Collector.evacuationBudget() > 0.31)
		failures += 4096;
	Collector.setEvacuation(false);
	// When liveTriggerRatio is positive, triggerBytes scales with the live set rather than triggerFraction.
	var smallFloor = 64 * 1024;
	Collector.setMinimumTriggerBytes(smallFloor);
	Collector.setLiveTriggerRatio(2.0);
	Collector.collectFully();
	var triggerAt2 = Collector.triggerBytes();
	Collector.setLiveTriggerRatio(0.5);
	var triggerAt05 = Collector.triggerBytes();
	if (keep.length != 20001 || keep[20000][7] != 7 || triggerAt05 <= smallFloor || triggerAt2 <= triggerAt05
		|| triggerAt2 < triggerAt05 * 4 - 4 || triggerAt2 > triggerAt05 * 4 + 4)
		failures += 8192;
	Collector.setLiveTriggerRatio(0.0);
	Collector.setMinimumTriggerBytes(minimum);
	return failures == 0 ? 42 : failures;
}
