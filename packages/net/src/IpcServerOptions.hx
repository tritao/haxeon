package haxeon.net;

import nativekit.ffi.NativeKitIoTypes.NativePipeListenOptions;
import nativekit.ffi.NativeKitIoTypes.PipeFlags;

/** Who may connect to an `IpcServer`, and how its connections behave. Zero leaves each limit at NativeKit's default. */
class IpcServerOptions {
	/** Lets every user of the machine connect; otherwise the system's rules for a new socket file or named pipe decide. */
	public var allUsers:Bool = false;

	/** How many connections the kernel queues (`0` is 512). */
	public var backlog:Int = 0;

	/** How many connections wait with NativeKit for `onConnection` (`0` is 128); further ones stay in the kernel's queue. */
	public var maxPending:Int = 0;

	/** Received bytes at which a connection's pipe is no longer read (`0` is 256 KiB). */
	public var readHighWaterBytes:Int64 = 0;

	/** Unsent bytes at which a connection's `write` answers `Err(Busy)` (`0` is 256 KiB). */
	public var writeHighWaterBytes:Int64 = 0;

	/** The defaults. */
	public function new() {}

	internal function nativeValue(path:String):NativePipeListenOptions {
		var native = NativePipeListenOptions();
		native.set_path(path);
		if (allUsers)
			native.set_flags(PipeFlags.AllUsers);
		native.set_backlog(backlog);
		native.set_max_pending(maxPending);
		native.set_read_high_water_bytes(readHighWaterBytes);
		native.set_write_high_water_bytes(writeHighWaterBytes);
		return native;
	}
}
