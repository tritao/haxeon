package haxeon.net;

import nativekit.ffi.NativeKitIoTypes.NativeUdpOptions;
import nativekit.ffi.NativeKitIoTypes.UdpFlags;

/** Where a `UdpSocket` is bound, and its limits. Zero leaves each limit at NativeKit's default. */
class UdpOptions {
	/** The IPv4 or IPv6 address to bind; null is `"127.0.0.1"`, and `"0.0.0.0"` or `"::"` every interface. */
	public var host:Null<String> = null;

	/** The port to bind; `0` takes a free one, which `UdpSocket.address` tells. */
	public var port:Int = 0;

	/** Lets several sockets bind the port, as the receivers of one multicast group do. */
	public var reuseAddress:Bool = false;

	/** Allows sending to broadcast addresses. */
	public var broadcast:Bool = false;

	/** An IPv6 socket takes no IPv4 datagrams. */
	public var ipv6Only:Bool = false;

	/** Received bytes at which the socket is no longer read (`0` is 256 KiB); the system then drops datagrams. */
	public var readHighWaterBytes:Int64 = 0;

	/** Unsent bytes at which `send` answers `Err(Busy)` (`0` is 256 KiB). */
	public var writeHighWaterBytes:Int64 = 0;

	/** The defaults, on `host` and `port`. */
	public function new(?host:String, port:Int = 0) {
		this.host = host;
		this.port = port;
	}

	internal function nativeValue():NativeUdpOptions {
		var native = NativeUdpOptions();
		if (host != null)
			native.set_host(host);
		native.set_port(NetAddress.checkPort(port, "UdpSocket.open"));
		var flags = UdpFlags.fromRaw(0);
		if (reuseAddress)
			flags = flags.insert(UdpFlags.ReuseAddress);
		if (broadcast)
			flags = flags.insert(UdpFlags.Broadcast);
		if (ipv6Only)
			flags = flags.insert(UdpFlags.Ipv6Only);
		native.set_flags(flags);
		native.set_read_high_water_bytes(readHighWaterBytes);
		native.set_write_high_water_bytes(writeHighWaterBytes);
		return native;
	}
}
