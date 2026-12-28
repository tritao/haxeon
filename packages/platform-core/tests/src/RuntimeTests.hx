import Support.misuses;
import Support.withEvents;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.app.RuntimeOptions;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;
import haxeon.platform.event.EventPump;
import std.async.Future;
import std.async.Promise;
import std.async.Timers;
import std.test.Expect;

/** A runtime's pump is its thread's event loop while it lives, and refuses work once it has ended. */
@:test function headlessLifecycle():Void {
	Expect.that(EventPump.current() == null);
	final runtime = Runtime.startHeadless();
	Expect.that(EventPump.current() == runtime.events && !runtime.isDisposed());
	runtime.dispose();
	runtime.dispose();
	Expect.that(runtime.isDisposed() && runtime.events.isDisposed() && EventPump.current() == null);
	misuses(Disposed, () -> _ = runtime.events.poll());
	misuses(Disposed, () -> _ = runtime.events.listen(_ -> {}));
}

/** NativeKit starts again once it has ended, and not before. */
@:test function oneRuntimeAtATime():Void {
	for (_ in 0...2) {
		final runtime = Runtime.startHeadless();
		defer runtime.dispose();
		misuses(InvalidState, () -> _ = Runtime.startHeadless());
	}
}

@:test function optionsReachTheNativeRecord():Void {
	final options = RuntimeOptions();
	options.eventQueueCapacity = 64;
	options.applicationId = "org.example.app";
	final native = options.nativeValue();
	Expect.equal(native.get_event_queue_capacity(), 64);
	Expect.equal(native.get_application_id() ?? "", "org.example.app");
	Runtime.startHeadless(options).dispose();
}

/** `AsyncRuntime.run` polls the pump until the work ends: timers fire, and what was posted runs meanwhile. */
@:test function asyncWorkRunsOverThePump():Void
	withEvents(events -> {
		var posted = false;
		final answer = AsyncRuntime.run(events, async () -> {
			events.post(() -> posted = true);
			await Timers.delay(5);
			return 6 * 7;
		});
		Expect.equal(answer, 42);
		Expect.that(posted);
	});

/** What the work throws, after it waited too, and its cancellation reach the caller; the pump goes on. */
@:test function asyncFailuresReachTheCaller():Void
	withEvents(events -> {
		final failure = Expect.throws(() -> AsyncRuntime.run(events, async () -> {
			await Timers.delay(1);
			throw Exception("late");
		}));
		Expect.equal(failure?.message ?? "", "late");
		_ = Expect.throws(() -> _ = AsyncRuntime.run(events, () -> {
			final promise = Promise<Int>();
			_ = promise.cancel();
			return promise.future;
		}));
		Expect.equal(AsyncRuntime.run(events, () -> Future.resolved(1)), 1);
	});
