package haxeon.platform.event;

import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.Result;

/** A polled event's fields and payload, as a value whose payload stays valid after the native event is released. */
internal struct EventSnapshot {
	public final kind:EventKind;
	public final source:Handle;
	public final request:haxe.Int64;
	public final result:Result;
	public final flags:Int;
	public final dataCount:Int;
	public final data:std.bytes.Bytes;

	public function new(kind:EventKind, source:Handle, request:haxe.Int64, result:Result,
			flags:Int, dataCount:Int, data:std.bytes.Bytes) {
		this.kind = kind;
		this.source = source;
		this.request = request;
		this.result = result;
		this.flags = flags;
		this.dataCount = dataCount;
		this.data = data;
	}
}
