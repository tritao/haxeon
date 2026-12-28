package haxeon.net;

import nativekit.ffi.NativeKitIoTypes.NativeTcpListenOptions;
import nativekit.ffi.NativeKitIoTypes.TcpFlags;

/** Where a `TcpServer` listens, and how its connections behave. Zero leaves each limit at NativeKit's default. */
class TcpServerOptions {
	/** The IPv4 or IPv6 address to listen on; null is `"127.0.0.1"`, and `"0.0.0.0"` or `"::"` every interface. */
	public var host:Null<String> = null;

	/** The port to listen on; `0` takes a free one, which `TcpServer.address` tells. */
	public var port:Int = 0;

	/**
	 * Shares the port with other servers of the same user that ask for it too, one in each of several processes: the kernel
	 * spreads new connections over them. Without effect where it does not do that, as on macOS and Windows.
	 */
	public var reusePort:Bool = false;

	/** An IPv6 server takes no IPv4 connections. */
	public var ipv6Only:Bool = false;

	/** How many connections the kernel queues (`0` is 512). */
	public var backlog:Int = 0;

	/** How many connections wait with NativeKit for `onConnection` (`0` is 128); further ones stay in the kernel's queue. */
	public var maxPending:Int = 0;

	/** Sends small writes at once (`TCP_NODELAY`). */
	public var noDelay:Bool = true;

	/** Seconds of silence after which the system probes a connection's peer (`0` never does). */
	public var keepAliveSeconds:Int = 0;

	/** Received bytes at which a connection's socket is no longer read (`0` is 256 KiB). */
	public var readHighWaterBytes:Int64 = 0;

	/** Unsent bytes at which a connection's `write` answers `Err(Busy)` (`0` is 256 KiB). */
	public var writeHighWaterBytes:Int64 = 0;

	/** The defaults, on `host` and `port`. */
	public function new(?host:String, port:Int = 0) {
		this.host = host;
		this.port = port;
	}

	internal function nativeValue():NativeTcpListenOptions {
		var native = NativeTcpListenOptions();
		if (host != null)
			native.set_host(host);
		native.set_port(NetAddress.checkPort(port, "TcpServer.listen"));
		var flags = TcpFlags.fromRaw(0);
		if (!noDelay)
			flags = flags.insert(TcpFlags.Delay);
		if (reusePort)
			flags = flags.insert(TcpFlags.ReusePort);
		if (ipv6Only)
			flags = flags.insert(TcpFlags.Ipv6Only);
		native.set_flags(flags);
		native.set_backlog(backlog);
		native.set_max_pending(maxPending);
		native.set_keepalive_seconds(keepAliveSeconds);
		native.set_read_high_water_bytes(readHighWaterBytes);
		native.set_write_high_water_bytes(writeHighWaterBytes);
		return native;
	}
}
