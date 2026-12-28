import haxeon.platform.BindingError;
import haxeon.platform.BindingErrorKind;
import haxeon.platform.core.Runtime;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.PlatformEvent;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;
import std.test.Expect;
import std.time.Instant;

/** Runs `test` with the events of a runtime of its own. */
function withEvents(test:(EventPump) -> Void):Void {
	scoped var runtime = Runtime.startHeadless();
	test(runtime.events);
}

/** Polls until `done`, for ten seconds at most. */
function pump(events:EventPump, done:() -> Bool):Void {
	final start = Instant.now();
	while (!done()) {
		if (!events.poll())
			events.wait(0.05);
		if (start.elapsed() > 10)
			throw Exception("nothing more happened");
	}
}

/** Expects `action` to throw a `BindingError` of `kind`. */
function misuses(kind:BindingErrorKind, action:() -> Void, ?location:SourceLocation):Void
	switch Expect.throws(action, location) {
		case null:
		case error is BindingError:
			Expect.equal(error.kind, kind, location);
		case error:
			Expect.that(false, 'expected a BindingError, got $error', location);
	}

/** The answer to the native request `id`, with no typed case, carrying `text`. */
function rawAnswer(id:Int64, text:String):PlatformEvent
	return Raw(EventKind.PluginEvent, Handle(0), id, NativeResult.Ok, 0, 0, Bytes.ofString(text));
