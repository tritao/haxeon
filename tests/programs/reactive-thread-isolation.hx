import std.reactive.Effect;
import std.reactive.ObservableSource;
import std.reactive.ReactiveDependencySet;
import std.reactive.ReactiveRuntime;
import std.reactive.Signal;
#if !wasm
import std.thread.Semaphore;
import std.thread.Thread;
#end

class ThreadScopeModel implements Observable {
	public var value:Int = 0;
	public function new() {}
}

function fail(message:String):Int {
	throw message;
}

function main():Int {
	var mainCollector = new ReactiveDependencySet(true);
	var workerCollector = new ReactiveDependencySet(true);
	var mainSource = new ObservableSource(3);
	var mainFresh:Null<ThreadScopeModel> = null;
	#if !wasm
	// A Wasm module runs on one thread: only native targets have a worker whose tracking could leak into the owner's.
	var workerSource = new ObservableSource(3);
	var workerStartedTracked = [false], workerRejectedMain = [false], workerFreshAllowed = [false];
	var ready = new Semaphore();
	var worker = Thread.spawn("reactive.isolation.worker", () -> {
		ready.acquire();
		workerStartedTracked[0] = ReactiveRuntime.isTracking();
		workerSource.recordFieldRead(2);
		ReactiveRuntime.withTracking(workerCollector, () -> {
			workerSource.recordFieldRead(1);
			var fresh = new ThreadScopeModel();
			fresh.value = 2;
			workerFreshAllowed[0] = true;
			var target = mainFresh;
			if (target != null) try target.value = 3 catch (_:Dynamic) workerRejectedMain[0] = true;
			return 0;
		});
	});
	#end
	ReactiveRuntime.withTracking(mainCollector, () -> {
		var created = new ThreadScopeModel();
		mainFresh = created;
		mainSource.recordFieldRead(0);
		#if !wasmgc
		std.memory.Collector.collectFully();
		#end
		#if !wasm
		ready.release();
		worker.join();
		#end
		created.value = 4;
		mainSource.recordFieldRead(2);
		return 0;
	});
	if (ReactiveRuntime.isTracking() || mainFresh == null || mainFresh.value != 4) return 1;
	if (mainCollector.pendingCount() != 2 || mainCollector.pendingSourceAt(0) != mainSource
		|| mainCollector.pendingFieldBitAt(0) != 0 || mainCollector.pendingSourceAt(1) != mainSource
		|| mainCollector.pendingFieldBitAt(1) != 2) return 2;
	#if !wasm
	if (workerStartedTracked[0] || !workerFreshAllowed[0] || !workerRejectedMain[0]) return 7;
	if (workerCollector.pendingCount() != 1 || workerCollector.pendingSourceAt(0) != workerSource
		|| workerCollector.pendingFieldBitAt(0) != 1) return 3;
	#end
	var restored = [false, false];
	ReactiveRuntime.withTracking(mainCollector, () -> {
		try ReactiveRuntime.withTracking(workerCollector, () -> fail("nested")) catch (_:Dynamic) {}
		restored[0] = ReactiveRuntime.isTracking();
		try ReactiveRuntime.withoutTracking(() -> {
			if (ReactiveRuntime.isTracking()) throw "tracked";
			return fail("untracked");
		})
			catch (_:Dynamic) {}
		restored[1] = ReactiveRuntime.isTracking();
		return 0;
	});
	if (!restored[0] || !restored[1] || ReactiveRuntime.isTracking()) return 4;
	#if !wasm
	var observedModel = new ThreadScopeModel();
	var observedSource = new ObservableSource(2);
	var observedSignal = new Signal(10);
	var effectRuns = 0;
	var effect = new Effect(() -> {
		var _ = observedModel.value + observedSignal.value;
		observedSource.recordFieldRead(0);
		effectRuns++;
	});
	var rejectedModel = [false],
		rejectedInvalidateField = [false],
		rejectedWakeField = [false],
		rejectedInvalidateAll = [false],
		rejectedSignal = [false],
		allowedUnobservedField = [false],
		rejectedFlush = [false];
	var invalidationWorker = Thread.spawn("reactive.invalidation.worker", () -> {
		try observedModel.value = 99 catch (_:Dynamic) rejectedModel[0] = true;
		try observedSource.invalidateField(0) catch (_:Dynamic) rejectedInvalidateField[0] = true;
		try observedSource.wakeFieldReaders(0) catch (_:Dynamic) rejectedWakeField[0] = true;
		try observedSource.invalidateReaders() catch (_:Dynamic) rejectedInvalidateAll[0] = true;
		try observedSignal.value = 20 catch (_:Dynamic) rejectedSignal[0] = true;
		// Field 1 has no readers, so invalidating it from a worker thread remains permitted.
		observedSource.invalidateField(1);
		allowedUnobservedField[0] = true;
	});
	invalidationWorker.join();
	if (!rejectedModel[0] || !rejectedInvalidateField[0] || !rejectedWakeField[0] || !rejectedInvalidateAll[0]
		|| !rejectedSignal[0] || !allowedUnobservedField[0]) {
		effect.dispose();
		return 8;
	}
	observedSource.invalidateField(0);
	var flushWorker = Thread.spawn("reactive.flush.worker", () -> {
		try ReactiveRuntime.flushEffects() catch (_:Dynamic) rejectedFlush[0] = true;
	});
	flushWorker.join();
	if (!rejectedFlush[0]) {
		effect.dispose();
		return 9;
	}
	ReactiveRuntime.flushEffects();
	effect.dispose();
	if (effectRuns != 2) return 10;
	var action = function():String return "tracked";
	ReactiveRuntime.withTracking(mainCollector, action);
	var before = std.memory.Collector.allocatedBytes();
	for (_ in 0...10000) ReactiveRuntime.withTracking(mainCollector, action);
	if (std.memory.Collector.allocatedBytes() != before) return 6;
	#end
	return 42;
}
