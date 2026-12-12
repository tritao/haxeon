import haxeon.ui.host.FrameGcScheduler;
import haxeon.ui.host.UiHostOptions;
import std.memory.CollectorMode;
import std.test.Expect;
#if !wasm
import std.memory.Collector;
#end

/** UI host options default to the Interactive collector mode. */
@:test function uiHostOptionsDefaultCollectorMode():Void {
	var options = new UiHostOptions();
	Expect.that(options.collectorMode == CollectorMode.Interactive,
		"UiHostOptions defaults to CollectorMode.Interactive");
}

#if !wasm
/** FrameGcScheduler applies the Interactive collector mode and respects HL_GC_* overrides. */
@:test function frameGcSchedulerCollectorMode():Void {
	var prevMinTrigger = Collector.minimumTriggerBytes();
	var prevLiveRatio = Collector.liveTriggerRatio();
	var prevEvac = Collector.evacuation();
	var prevEvacBudget = Collector.evacuationBudget();
	var prevEvacSparsity = Collector.evacuationSparsity();
	var prevConcurrentMark = Collector.concurrentMark();
	defer {
		Collector.setConcurrentMark(false);
		Collector.setEvacuation(prevEvac);
		Collector.setEvacuationBudget(prevEvacBudget);
		Collector.setEvacuationSparsity(prevEvacSparsity);
		Collector.setLiveTriggerRatio(prevLiveRatio);
		Collector.setMinimumTriggerBytes(prevMinTrigger);
		if (prevConcurrentMark)
			Collector.setConcurrentMark(true);
	}

	// Default interactive mode enables concurrent marking and bounds the trigger.
	FrameGcScheduler.fromSettings(true, _ -> null, CollectorMode.Interactive);
	Expect.that(!Collector.evacuation(), "Interactive mode disables evacuation");
	Expect.that(Collector.minimumTriggerBytes() == FrameGcScheduler.MinTriggerBytes,
		"Interactive mode sets the UI minimum trigger floor");
	Expect.that(Collector.liveTriggerRatio() > 0.74 && Collector.liveTriggerRatio() < 0.76,
		"Interactive mode sets the bounded live trigger ratio");
	Expect.that(Collector.concurrentMark(), "Interactive mode enables concurrent marking");

	// Explicit HL_GC_CONCURRENT_MARK override prevents FrameGcScheduler from turning concurrent mark back on.
	Collector.setConcurrentMark(false);
	FrameGcScheduler.fromSettings(true, name -> name == "HL_GC_CONCURRENT_MARK" ? "0" : null,
		CollectorMode.Interactive);
	Expect.that(!Collector.concurrentMark(), "HL_GC_CONCURRENT_MARK override is respected");
}
#end
