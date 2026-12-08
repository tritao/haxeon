package haxeon.audio;

import haxeon.platform.BindingError;

import std.thread.Condition;
import std.thread.Semaphore;
import std.thread.Thread;

private typedef PreparationJob<T> = {
	var prepare:Void->T;
	var ready:T->Void;
	var failed:Dynamic->Void;
	var discard:T->Void;
}
private typedef PreparationResult<T> = {
	var job:PreparationJob<T>;
	var value:Null<T>;
	var error:Dynamic;
	var success:Bool;
}

/** Bounded worker for score compilation, patch/sample preparation and SF2 loading.
 * Publish results with update() on the owning control thread. Audio timing stays native.
 * ready() takes ownership when it returns successfully; discard() handles cancellation
 * and failed publication. Dispose joins the worker and discards unpublished values.
 */
class AudioPreparation<T> implements Disposable {
	final condition = new Condition();
	final finished = new Semaphore();
	final jobs:Array<PreparationJob<T>> = [];
	final results:Array<PreparationResult<T>> = [];
	final capacity:Int;
	var outstanding:Int = 0;
	var closed:Bool = false;
	var disposed:Bool = false;

	/** A worker holding at most `capacity` jobs at once, from 1 to 64. */
	public function new(capacity:Int = 8) {
		if (capacity < 1 || capacity > 64) throw BindingError.invalidArgument("AudioPreparation.new",
			"Audio preparation capacity must be 1..64");
		this.capacity = capacity;
		#if !wasm
		Thread.spawn("haxeon.audio.preparation", run);
		#end
	}
	/** Returns false without taking ownership when the bounded queue is full. */
	public function submit(@:escaping prepare:Void->T, @:escaping ready:T->Void, @:escaping failed:Dynamic->Void,
			@:escaping discard:T->Void):Bool {
		condition.acquire();
		if (closed || outstanding == capacity) {
			condition.release();
			return false;
		}
		var job:PreparationJob<T> = {prepare: prepare, ready: ready, failed: failed, discard: discard};
		outstanding++;
		#if wasm
		condition.release();
		var result = execute(job);
		condition.acquire();
		results.push(result);
		condition.release();
		#else
		jobs.push(job);
		condition.signal();
		condition.release();
		#end
		return true;
	}
	function execute(job:PreparationJob<T>):PreparationResult<T> {
		try return {job: job, value: job.prepare(), error: null, success: true}
		catch (error:Dynamic) return {job: job, value: null, error: error, success: false};
	}
	#if !wasm
	function run():Void {
		while (true) {
			condition.acquire();
			while (jobs.length == 0 && !closed) condition.wait();
			if (closed) {
				condition.release();
				break;
			}
			var job:PreparationJob<T> = cast jobs.shift();
			condition.release();
			var result = execute(job);
			condition.acquire();
			results.push(result);
			condition.release();
		}
		finished.release();
	}
	#end
	/** Deliver completed work outside the worker mutex. */
	public function update():Void {
		if (disposed) throw BindingError.disposed("AudioPreparation.update", "Audio preparation worker disposed");
		condition.acquire();
		var ready = results.copy();
		results.truncate(0);
		outstanding -= ready.length;
		condition.release();
		var failure:Dynamic = null, failed = false;
		for (result in ready) {
			try {
				if (disposed) {
					if (result.success) result.job.discard(cast result.value);
				} else if (!result.success) result.job.failed(result.error);
				else {
					var value:T = cast result.value;
					try result.job.ready(value) catch (error:Dynamic) {
						var cleanup:Dynamic = null, cleanupFailed = false;
						try result.job.discard(value) catch (discardError:Dynamic) {
							cleanupFailed = true;
							cleanup = discardError;
						}
						result.job.failed(error);
						if (cleanupFailed) throw cleanup;
					}
				}
			} catch (error:Dynamic) {
				if (!failed) {
					failed = true;
					failure = error;
				}
			}
		}
		if (failed) throw failure;
	}
	public function dispose():Void {
		if (disposed) return;
		condition.acquire();
		closed = true;
		jobs.truncate(0);
		condition.broadcast();
		condition.release();
		#if !wasm
		finished.acquire();
		#end
		condition.acquire();
		var abandoned = results.copy();
		results.truncate(0);
		outstanding = 0;
		condition.release();
		disposed = true;
		var failure:Dynamic = null, failed = false;
		for (result in abandoned) if (result.success) {
			try result.job.discard(cast result.value) catch (error:Dynamic) {
				if (!failed) {
					failed = true;
					failure = error;
				}
			}
		}
		if (failed) throw failure;
	}
}
