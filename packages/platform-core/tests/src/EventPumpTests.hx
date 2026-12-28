import Support.misuses;
import Support.pump;
import Support.withEvents;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.event.PlatformEvent;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.Modifiers;
import std.test.Expect;
import std.thread.Thread;
import std.time.Clock;
import std.time.Instant;

/** What was posted runs at the next poll, in order, and an empty queue polls false. */
@:test function postedActionsRunInOrder():Void
	withEvents(events -> {
		while (events.poll()) {}
		final log:Array<Int> = [];
		for (index in 0...3)
			events.post(() -> log.push(index));
		Expect.equal(log.length, 0);
		Expect.that(events.poll());
		Expect.equal(log.join(" "), "0 1 2");
		while (events.poll()) {}
		Expect.that(!events.poll());
	});

/** A posted action that throws reaches the poll, and those after it run at the next one, before what was posted since. */
@:test function postedFailureKeepsTheRest():Void
	withEvents(events -> {
		final log:Array<String> = [];
		events.post(() -> {
			events.post(() -> log.push("since"));
			throw Exception("posted");
		});
		events.post(() -> log.push("rest"));
		Expect.equal(Expect.throws(() -> _ = events.poll())?.message ?? "", "posted");
		Expect.equal(log.length, 0);
		pump(events, () -> log.length == 2);
		Expect.equal(log.join(" "), "rest since");
	});

/** An action another thread posts wakes a wait, and runs on the thread that polls. */
@:test function postWakesAWait():Void
	withEvents(events -> {
		while (events.poll()) {}
		var ran = false;
		final start = Instant.now();
		final poster = Thread.spawn("test.post", () -> {
			Clock.sleep(0.05);
			events.post(() -> ran = true);
		});
		while (!ran && start.elapsed() < 10) {
			events.wait(10);
			while (events.poll()) {}
		}
		poster.join();
		Expect.that(ran);
		Expect.that(start.elapsed() < 5, "the wait slept through the post");
	});

/** Every listener hears an event, one that leaves while it is dispatched included; none hears one after it left. */
@:test function listenersComeAndGo():Void
	withEvents(events -> {
		final log:Array<String> = [];
		var second:Null<EventSubscription> = null;
		final first = events.listen(_ -> {
			log.push("first");
			second?.dispose();
		});
		second = events.listen(_ -> log.push("second"));
		events.dispatch(WindowClose(Handle(7)));
		events.dispatch(WindowClose(Handle(7)));
		Expect.equal(log.join(" "), "first second first");
		first.dispose();
		first.dispose();
		Expect.that(first.isDisposed());
		events.dispatch(WindowClose(Handle(7)));
		Expect.equal(log.length, 3);
	});

/** A listener that throws does not keep the event from the others; the first failure reaches the dispatch. */
@:test function listenerFailureReachesTheDispatch():Void
	withEvents(events -> {
		var heard = 0;
		scoped var broken = events.listen(_ -> throw Exception("first"));
		scoped var worse = events.listen(_ -> throw Exception("second"));
		scoped var fine = events.listen(_ -> heard++);
		Expect.equal(Expect.throws(() -> events.dispatch(WindowClose(Handle(1))))?.message ?? "", "first");
		Expect.equal(heard, 1);
	});

/** A source's listener hears that source alone, and a key one of them takes goes no further among them. */
@:test function sourceRoutes():Void
	withEvents(events -> {
		final log:Array<String> = [];
		scoped var taker = events.listenSource(Handle(1), event -> {
			log.push("taker");
			return true;
		});
		scoped var later = events.listenSource(Handle(1), event -> {
			log.push("later");
			return false;
		});
		scoped var other = events.listenSource(Handle(2), event -> {
			log.push("other");
			return false;
		});
		events.dispatch(Key(Handle(1), A, 0, Press, Modifiers.empty()));
		Expect.equal(log.join(" "), "taker");
		// Only a key can be taken: every listener of a window hears that it closes.
		events.dispatch(WindowClose(Handle(1)));
		Expect.equal(log.join(" "), "taker taker later");
		events.dispatch(WindowClose(Handle(2)));
		Expect.equal(log.join(" "), "taker taker later other");
		misuses(InvalidArgument, () -> _ = events.listenSource(Handle(0), _ -> false));
	});

/** Only the owner of an external pump shuts it down by hand. */
@:test function externalPump():Void {
	withEvents(events -> misuses(InvalidState, events.shutdownExternal));
	final external = EventPump.forExternalRuntime();
	Expect.that(EventPump.current() == external);
	external.shutdownExternal();
	external.shutdownExternal();
	Expect.that(external.isDisposed() && EventPump.current() == null);
}
