import Support.misuses;
import Support.rawAnswer;
import Support.withEvents;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.async.Task;
import haxeon.platform.core.Runtime;
import haxeon.platform.event.Completion;
import haxeon.platform.event.PlatformEvent;
import haxeon.platform.resource.Resource;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.TaskHandle;
import std.async.Outcome;
import std.bytes.Bytes;
import std.fs.Files;
import std.fs.TempDir;
import std.test.Expect;

/** The text `rawAnswer` carries. */
function text(event:PlatformEvent):Outcome<String>
	return switch event {
		case Raw(_, _, _, _, _, _, bytes): Success(bytes.toString());
		case _: Stopped;
	};

function cancelled():Outcome<String>
	return Cancelled;

function broken():Outcome<String>
	throw Exception("bad payload");

/** An answer settles the request of its number, once, and no other. */
@:test function answersFindTheirRequest():Void
	withEvents(events -> {
		final requests = events.requests, log:Array<String> = [];
		for (id in [11, 12])
			requests.trackNative(id, text).onComplete(outcome -> log.push('$id ${outcome.match(Success("yes"))}'));
		Expect.equal(requests.pending(), 2);
		events.dispatch(rawAnswer(12, "yes"));
		events.dispatch(rawAnswer(12, "again"));
		events.dispatch(rawAnswer(13, "nobody's"));
		Expect.equal(log.join(", "), "12 true");
		Expect.equal(requests.pending(), 1);
		events.dispatch(rawAnswer(11, "yes"));
		Expect.equal(log.join(", "), "12 true, 11 true");
		Expect.equal(requests.pending(), 0);
	});

@:test function requestsRefuseMisuse():Void
	withEvents(events -> {
		final requests = events.requests;
		misuses(InvalidArgument, () -> _ = requests.trackNative(0, text));
		final tracked = requests.trackNative(5, text);
		misuses(InvalidState, () -> _ = requests.trackNative(5, text));
		misuses(InvalidArgument, () -> _ = Task.adopt(TaskHandle(0)));
		misuses(InvalidArgument, () -> _ = Resource(""));
		events.dispatch(rawAnswer(5, ""));
		Expect.that(tracked.isComplete());
	});

/** Cancelling asks NativeKit, whose answer still settles the request. */
@:test function cancellingAsksNativeKit():Void
	withEvents(events -> {
		var asked = 0, outcomes = 0;
		final future = events.requests.trackNative(21, _ -> cancelled(), () -> asked++);
		future.onComplete(outcome -> if (outcome.match(Cancelled)) outcomes++);
		_ = future.cancel();
		Expect.equal(asked, 1);
		Expect.equal(outcomes, 0);
		events.dispatch(rawAnswer(21, ""));
		Expect.equal(outcomes, 1);
	});

/** A decoder that throws has a bug: its future stops, and the dispatch throws. */
@:test function decoderFailureStopsTheRequest():Void
	withEvents(events -> {
		var stopped = false;
		final future = events.requests.trackNative(31, _ -> broken());
		future.onComplete(outcome -> stopped = outcome.match(Stopped));
		Expect.equal(Expect.throws(() -> events.dispatch(rawAnswer(31, "")))?.message ?? "", "bad payload");
		Expect.that(stopped);
		Expect.equal(events.requests.pending(), 0);
	});

/** A task's progress leaves it pending; its failure is an `Err`, not a throw. */
@:test function taskAnswers():Void
	withEvents(events -> {
		final requests = events.requests, source = Handle(900001);
		final done = requests.trackTask(Task.adopt(TaskHandle(source.rawValue)), bytes -> bytes.length);
		Expect.that(requests.complete(TaskProgress(source, Bytes.alloc(0))) && !done.isComplete());
		var length = 0;
		done.onComplete(outcome -> if (outcome is Success(Ok(value))) length = value);
		Expect.that(requests.complete(TaskComplete(source, Bytes.alloc(7))));
		Expect.equal(length, 7);
		Expect.that(!requests.complete(TaskComplete(source, Bytes.alloc(7))));
		final failing = requests.trackTask(Task.adopt(TaskHandle(source.rawValue)), bytes -> bytes.length);
		var missing = false;
		failing.onComplete(outcome -> missing = outcome.match(Success(Err(NotFound))));
		Expect.that(requests.complete(TaskFailed(source, NotFound, Bytes.alloc(0))));
		Expect.that(missing);
	});

/** What is pending when the runtime ends is cancelled, and nothing can be asked after. */
@:test function runtimeEndCancelsRequests():Void {
	final runtime = Runtime.startHeadless(), requests = runtime.events.requests;
	var cancelled = false;
	requests.trackNative(41, text).onComplete(outcome -> cancelled = outcome.match(Cancelled));
	runtime.dispose();
	Expect.that(cancelled);
	Expect.equal(requests.pending(), 0);
	misuses(Disposed, () -> _ = requests.trackNative(42, text));
}

/** A request NativeKit itself answers: a file's bytes, and a missing file's failure. */
@:test function loadsAResource():Void
	withEvents(events -> {
		scoped var directory = TempDir.create("platform-core-").unwrap();
		final path = directory.path.join("resource.txt");
		Files.writeText(path, "olá").unwrap();
		final loaded = AsyncRuntime.run(events, () -> events.requests.loadResource(Resource('file://$path')));
		Expect.equal(loaded.unwrap().toString(), "olá");
		final missing = AsyncRuntime.run(events, () -> events.requests.loadResource(Resource('file://$path.none')));
		// NativeKit does not say which failure: it is an answer here, not a throw.
		Expect.that(missing.isErr(), '$missing');
	});
