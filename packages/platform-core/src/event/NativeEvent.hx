package haxeon.platform.event;

import haxeon.platform.BindingError;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.Result;

/**
 * The event a pump polled into its buffer and has not released yet, and the decoding of events. A pump keeps one and
 * reads each polled event through it (`hold`), so a poll makes no object for the event itself.
 */
internal class NativeEvent {
	/** The payload of every event without one: it is never written. */
	static final EMPTY = std.bytes.Bytes.alloc(0);

	public private(set) var kind:EventKind = EventKind.None;
	public private(set) var source:Handle;
	public private(set) var request:Int64;
	public private(set) var result:Result = Result.Ok;
	public private(set) var flags:Int = 0;
	public private(set) var dataCount:Int = 0;
	public private(set) var dataSize:Int64;
	var held:Bool = false;

	@:allow(haxeon.platform.event.EventPump)
	private function new(final event:Event) {
		source = event.get_source();
		request = event.get_request_id();
		dataSize = event.get_data_size();
	}

	/** Reads the event just polled into the buffer, which this then holds until `release`. */
	@:allow(haxeon.platform.event.EventPump)
	function hold():Void {
		kind = event.get_kind();
		source = event.get_source();
		request = event.get_request_id();
		result = event.get_result();
		flags = event.get_flags();
		dataCount = event.get_data_count();
		dataSize = event.get_data_size();
		held = true;
	}

	/** Copies the native payload. The returned bytes remain valid after release. */
	public function payload():std.bytes.Bytes {
		ensureOpen();
		return dataSize == 0 ? EMPTY : event.get_data_bytes();
	}

	/** The event as a managed snapshot: its fields and a copy of its payload. */
	public function snapshot():EventSnapshot
		return EventSnapshot(kind, source, request, result, flags, dataCount,
			kind == EventKind.None ? EMPTY : payload());

	/** Decodes a managed event snapshot without retaining native memory. */
	public static function decodeSnapshot(context:EventSnapshot):Delivery {
		if (context.kind == EventKind.None)
			return Nothing;
		var answer = ServiceEventDecoder.decode(context);
		if (answer == null) answer = ResourceEventDecoder.decode(context);
		if (answer != null)
			return answer;
		var value = WindowEventDecoder.decode(context);
		if (value == null) value = InputEventDecoder.decode(context);
		return Happened(value ?? Raw(context.kind, context.source, context.request,
			context.result, context.flags, context.dataCount, context.data));
	}

	static function isAudioKind(kind:EventKind):Bool
		return switch kind {
			case EventKind.AudioClipReady | EventKind.AudioClipLoadFailed
				| EventKind.AudioVoiceReady | EventKind.AudioVoiceLoadFailed
				| EventKind.AudioVoiceComplete | EventKind.AudioVoiceStolen
				| EventKind.AudioVoiceVirtualized | EventKind.AudioVoiceResumed
				| EventKind.AudioVoiceStreamFailed | EventKind.AudioDeviceStarted
				| EventKind.AudioDeviceStopped | EventKind.AudioDeviceRerouted
				| EventKind.AudioDeviceInterruptionBegan | EventKind.AudioDeviceInterruptionEnded:
				true;
			case _: false;
		}

	@:allow(haxeon.platform.event.EventPump)
	static function isHttpServerKind(kind:EventKind):Bool
		return kind == EventKind.HttpServerRequest || kind == EventKind.HttpServerBodyData
			|| kind == EventKind.HttpServerWriteDrain || kind == EventKind.HttpServerRequestClosed
			|| kind == EventKind.HttpServerWsMessage;

	@:allow(haxeon.platform.event.EventPump)
	static function isIoKind(kind:EventKind):Bool
		return kind == EventKind.IoAccept || kind == EventKind.IoConnected || kind == EventKind.IoData
			|| kind == EventKind.IoWriteDrain || kind == EventKind.IoClosed || kind == EventKind.DnsComplete;

	/** Decodes the held event, without releasing it. */
	public function decode(?httpHandler:(Event) -> Null<() -> Void>,
			?audioHandler:(Event) -> Null<() -> Void>,
			?httpServerHandler:(Event) -> Null<() -> Void>,
			?ioHandler:(Event) -> Null<() -> Void>):Delivery {
		if (kind == EventKind.HttpHeaders || kind == EventKind.HttpComplete || kind == EventKind.HttpDataAvailable
			|| kind == EventKind.HttpProgress) {
			if (httpHandler != null) {
				ensureOpen();
				var deliver = httpHandler(event);
				return deliver == null ? Nothing : Handled(deliver);
			}
		}
		if (httpServerHandler != null && isHttpServerKind(kind)) {
			ensureOpen();
			var deliver = httpServerHandler(event);
			return deliver == null ? Nothing : Handled(deliver);
		}
		if (ioHandler != null && isIoKind(kind)) {
			ensureOpen();
			var deliver = ioHandler(event);
			return deliver == null ? Nothing : Handled(deliver);
		}
		if (audioHandler != null && isAudioKind(kind)) {
			ensureOpen();
			var deliver = audioHandler(event);
			return deliver == null ? Nothing : Handled(deliver);
		}
		return decodeSnapshot(snapshot());
	}

	/** Decodes and releases the held event, including when decoding throws. */
	public function take(?httpHandler:(Event) -> Null<() -> Void>,
			?audioHandler:(Event) -> Null<() -> Void>,
			?httpServerHandler:(Event) -> Null<() -> Void>,
			?ioHandler:(Event) -> Null<() -> Void>):Delivery {
		defer release();
		return decode(httpHandler, audioHandler, httpServerHandler, ioHandler);
	}

	/**
	 * Gives the held event to the decoder that owns its kind and releases it, as `take` does, but answers the decoder's
	 * delivery itself: a server's events, of which there are several a request, make no `Delivery` on the way.
	 */
	public function takeHandled(handler:(Event) -> Null<() -> Void>):Null<() -> Void> {
		ensureOpen();
		defer release();
		return handler(event);
	}

	/** Releases the native payload. Returns false when nothing is held. */
	public function release():Bool {
		if (!held) return false;
		NativeKit.nk_event_release(event);
		held = false;
		return true;
	}

	function ensureOpen():Void
		if (!held) throw BindingError.disposed("NativeEvent.ensureOpen",
			"NativeKit event has already been released");
}
