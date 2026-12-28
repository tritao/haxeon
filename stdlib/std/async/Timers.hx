package std.async;

#if wasm
import runtime.wasm.Callbacks;
import runtime.wasm.HaxeonHost;
#else
import std.thread.AtomicBool;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
#end

/**
 * Portable one-shot async timers returning `Future<Void>`.
 *
 * On Wasm targets, timers use the host's `setTimeout` / `clearTimeout` bridge (`runtime.wasm.HaxeonHost`).
 * On native targets, each pending delay waits on a cancellable `std.thread.Semaphore` in a background
 * thread so `future.cancel()` wakes immediately without waiting for the full delay duration. The future settles on the
 * thread that asked for the delay, as its event loop is pumped, when it has one (`AsyncLoop.current`), and else on the
 * background thread.
 */
class Timers {
	/**
	 * Returns a `Future<Void>` that completes after `milliseconds` (clamped to `>= 0`).
	 * Calling `cancel()` on the returned future cancels the underlying timer and settles as `Cancelled`.
	 */
	public static function delay(milliseconds:Int):Future<Void> {
		final delayMs = milliseconds < 0 ? 0 : milliseconds;
		final promise = Promise<Void>();
		#if wasm
		var timerId = 0;
		var callbackId = 0;
		final clearPending = () -> {
			if (timerId != 0) {
				final activeTimer = timerId;
				timerId = 0;
				HaxeonHost.clearTimeout(activeTimer);
			}
			if (callbackId != 0) {
				final activeCallback = callbackId;
				callbackId = 0;
				Callbacks.unregisterHost(activeCallback);
			}
		};
		callbackId = Callbacks.registerHost(() -> {
			timerId = 0;
			callbackId = 0;
			promise.complete();
		});
		timerId = HaxeonHost.setTimeout(delayMs, callbackId);
		promise.setControls(() -> {
			clearPending();
			promise.cancel();
		}, clearPending);
		#else
		if (delayMs == 0) {
			promise.complete();
			return promise.future;
		}
		final wake = Semaphore(0);
		final settled = AtomicBool(false);
		final driver = AsyncLoop.current();
		if (driver == null) promise.future.guard = Mutex();
		promise.setControls(() -> {
			if (settled.compareExchange(false, true)) {
				wake.release();
				promise.cancel();
			}
		}, () -> {
			if (settled.compareExchange(false, true))
				wake.release();
		});
		final timeoutSeconds = delayMs / 1000.0;
		Thread.spawn("std.async.Timers.delay", () -> {
			if (wake.tryAcquire(timeoutSeconds)) return;
			final fire = () -> {
				if (settled.compareExchange(false, true))
					promise.complete();
			};
			if (driver == null) fire();
			else driver.schedule(fire);
		});
		#end
		return promise.future;
	}
}
