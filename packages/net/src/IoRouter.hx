package haxeon.net;

import haxeon.platform.BindingError;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;

/** Takes NativeKit's socket, pipe and host name events from the pump to the objects they are for. */
internal class IoRouter {
	/** What reading puts bytes in before they are copied to a piece of their size. Only the polling thread uses it. */
	public static final scratch = Bytes.alloc(65536);

	/** The delivery of an event that nothing in the program waits for. */
	public static function settled():Void {}

	/** What answers how to deliver an event, by the handle it is for. NativeKit gives a handle again only after millions. */
	static final receivers:Map < Int, (EventKind, NativeResult) -> (() -> Void) > = [];

	/** Sends the events of `handle` to `receiver`, until `detach`. */
	public static function attach(events:EventPump, handle:Int,
			escaping receiver:(EventKind, NativeResult) -> (() -> Void)):Void {
		install(events);
		receivers.set(handle, receiver);
	}

	/** Ends `attach`. */
	public static function detach(handle:Int):Void
		receivers.remove(handle);

	/** Has `events` bring its I/O events here. */
	public static function install(events:EventPump):Void
		events.setIoHandler(decodeEvent);

	/** Throws unless `events` is there to answer through. */
	public static function requirePump(events:EventPump, operation:String):Void {
		if (events == null)
			throw BindingError.invalidArgument(operation, "Sockets answer through an event pump");
	}

	/** The event pump of this thread, for an operation that is given none. */
	public static function currentPump(operation:String):EventPump
		return EventPump.current() ?? throw BindingError.invalidState(operation,
			"This thread has no event pump: start a Runtime on it, or call this from AsyncRuntime.run");

	static function decodeEvent(event:Event):() -> Void {
		var kind = event.get_kind();
		if (kind == EventKind.DnsComplete)
			return Dns.decode(event);
		var receiver = receivers.get(event.get_source().rawValue);
		return receiver == null ? settled : receiver(kind, event.get_result());
	}
}
