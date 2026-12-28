package haxeon.net;

import nativekit.ffi.NativeKitIoTypes.NativePipeConnectOptions;

/** How `IpcPipe.connect` connects. Zero leaves each limit at NativeKit's default. */
class IpcConnectOptions {
	/** Received bytes at which the pipe is no longer read (`0` is 256 KiB). */
	public var readHighWaterBytes:Int64 = 0;

	/** Unsent bytes at which `write` answers `Err(Busy)` (`0` is 256 KiB). */
	public var writeHighWaterBytes:Int64 = 0;

	/** The defaults. */
	public function new() {}

	internal function nativeValue(path:String):NativePipeConnectOptions {
		var native = NativePipeConnectOptions();
		native.set_path(path);
		native.set_read_high_water_bytes(readHighWaterBytes);
		native.set_write_high_water_bytes(writeHighWaterBytes);
		return native;
	}
}
