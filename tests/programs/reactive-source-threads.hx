#if !wasm
import std.reactive.ReactiveDependencySet;
import std.reactive.ReactiveSource;
import std.reactive.Signal;
import std.thread.Semaphore;
import std.thread.Thread;
function launch(sources:Array<ReactiveSource>, ready:Semaphore, go:Semaphore):Thread<Void> {
	return Thread.spawn("reactive.sources", () -> {
		ready.release();
		go.acquire();
		for (i in 0...2000) sources.push(new Signal<Int>(0));
	});
}
function main():Int {
	var lists:Array<Array<ReactiveSource>>= [], ready = new Semaphore(), go = new Semaphore();
	var workers:Array<Thread<Void>> = [];
	for (i in 0...8) {
		var list:Array<ReactiveSource>= [];
		lists.push(list);
		workers.push(launch(list, ready, go));
	}
	for (i in 0...8) ready.acquire();
	for (i in 0...8) go.release();
	for (worker in workers) worker.join();
	var sources:Array<ReactiveSource>= [];
	for (list in lists) for (source in list) sources.push(source);
	var reader = new ReactiveDependencySet();
	reader.setDependencies(sources, 0, sources.length);
	if (reader.dependencyCount() != 16000) return 1;
	reader.setDependencies(sources, 0, sources.length);
	if (reader.dependencyCount() != 16000) return 2;
	for (list in lists) {
		var signal:Signal<Int>= cast list[0];
		signal.value = 1;
		if (!reader.dirty) return 3;
		reader.setDependencies(sources, 0, sources.length);
	}
	reader.clearDependencies();
	return 42;
}
#else
function main():Int return 42;
#end
