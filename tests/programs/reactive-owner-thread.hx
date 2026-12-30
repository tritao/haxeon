import runtime.ValueText;
import std.reactive.Effect;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;
#if !wasm
import std.thread.Thread;
#end

class OwnerModel implements Observable {
	public var count:Int = 0;
	public var unread:Int = 0;
	public function new() {}
}

function main():Int {
	var model = new OwnerModel();
	var signal = new Signal<Int>(0);
	var unobserved = new Signal<String>("zero");
	var observedModel = 0, observedSignal = 0;
	#if !wasm
	// A Wasm module runs on one thread, which owns every graph: only native targets have another thread to reject.
	var earlySource = new Signal<Int>(0), earlyError = [""], earlyRuns = [0], workerRuns = [0];
	var subscribeEarly:Void->Void = () -> {
		try {
			new Effect(() -> {
				earlyRuns[0]++;
				earlySource.value;
			});
		} catch (error:Dynamic) earlyError[0] = ValueText.of(error);
	};
	Thread.spawn("reactive.owner.early", subscribeEarly).join();
	if (earlyError[0].utf8Bytes().indexOf("subscribe") < 0 || earlyError[0].utf8Bytes().indexOf("non-owner thread") < 0)
		return 8;
	#end
	var effect = new Effect(() -> {
		observedModel = model.count;
		observedSignal = signal.value;
	});
	#if !wasm
	var failures = ["", "", ""], workerPassed = [false];
	Thread.spawn("reactive.owner.worker", () -> {
		try model.count = 1 catch (error:Dynamic) failures[0] = ValueText.of(error);
		try signal.value = 1 catch (error:Dynamic) failures[1] = ValueText.of(error);
		try {
			new Effect(() -> {
				workerRuns[0]++;
				model.count;
			});
		} catch (error:Dynamic) failures[2] = ValueText.of(error);
		model.unread = 7;
		unobserved.value = "ready";
		workerPassed[0] = model.unread == 7 && unobserved.value == "ready";
	}).join();
	if (!workerPassed[0] || model.count != 0 || signal.value != 0 || effect.dirty) return 1;
	if (failures[0].utf8Bytes().indexOf("OwnerModel.count") < 0
		|| failures[0].utf8Bytes().indexOf("non-owner thread") < 0) return 2;
	if (failures[1].utf8Bytes().indexOf("Signal.value") < 0 || failures[1].utf8Bytes().indexOf("non-owner thread") < 0)
		return 3;
	if (failures[2].utf8Bytes().indexOf("subscribe") < 0 || failures[2].utf8Bytes().indexOf("non-owner thread") < 0)
		return 4;
	#end
	model.count = 2;
	signal.value = 2;
	if (!effect.dirty) return 5;
	ReactiveRuntime.flushEffects();
	if (observedModel != 2 || observedSignal != 2 || effect.dirty) return 6;
	#if !wasm
	if (earlyRuns[0] != 1 || workerRuns[0] != 1) return 11;
	var start = std.memory.Collector.allocatedBytes();
	for (i in 0...10000) {
		model.unread = i;
		unobserved.value = i % 2 == 0 ? "even" : "odd";
	}
	if (std.memory.Collector.allocatedBytes() != start) return 7;
	#end
	return 42;
}
