package haxeon.net;

import nativekit.ffi.NativeKitIoTypes.NativeTcpConnectOptions;
import nativekit.ffi.NativeKitIoTypes.TcpFlags;

/** How `TcpSocket.connect` connects. Zero leaves each limit at NativeKit's default. */
class TcpConnectOptions {
	/** The time to look the name up and connect, in milliseconds (`0` leaves it to the system, which may take minutes). */
	public var timeoutMs:Int = 0;

	/** Sends small writes at once (`TCP_NODELAY`). */
	public var noDelay:Bool = true;

	/** Seconds of silence after which the system probes the peer (`0` never does). */
	public var keepAliveSeconds:Int = 0;

	/** Received bytes at which the socket is no longer read (`0` is 256 KiB). */
	public var readHighWaterBytes:Int64 = 0;

	/** Unsent bytes at which `write` answers `Err(Busy)` (`0` is 256 KiB). */
	public var writeHighWaterBytes:Int64 = 0;

	/** The defaults, with a time limit of `timeoutMs`. */
	public function new(timeoutMs:Int = 0)
		this.timeoutMs = timeoutMs;

	internal function nativeValue(host:String, port:Int):NativeTcpConnectOptions {
		var native = NativeTcpConnectOptions();
		native.set_host(host);
		native.set_port(NetAddress.checkPort(port, "TcpSocket.connect"));
		native.set_timeout_ms(timeoutMs);
		if (!noDelay)
			native.set_flags(TcpFlags.Delay);
		native.set_keepalive_seconds(keepAliveSeconds);
		native.set_read_high_water_bytes(readHighWaterBytes);
		native.set_write_high_water_bytes(writeHighWaterBytes);
		return native;
	}
}
