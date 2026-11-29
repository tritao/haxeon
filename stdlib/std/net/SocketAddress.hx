package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import std.bytes.Bytes;
import std.net.NetNatives;

/** An IP address and a port: where a socket is bound or connected. */
class SocketAddress {
	/** The address. */
	public final ip:IpAddress;

	/** 0 to 65535; binding port 0 picks a free one, which the socket's `localAddress` reports. */
	public final port:Int;

	/** `ip` and `port`; a port outside 0 to 65535 throws. */
	public function new(ip:IpAddress, port:Int) {
		if (port < 0 || port > 65535)
			throw new Exception('std.net.SocketAddress: the port $port is outside 0 to 65535');
		this.ip = ip;
		this.port = port;
	}

	/** Whether `other` is the same address and port. */
	public function equals(other:SocketAddress):Bool
		return port == other.port && ip.equals(other.ip);

	/** `127.0.0.1:80`, or `[::1]:80` for IPv6. */
	public function toString():String
		return (ip.isV6() ? '[$ip]' : ip.toString()) + ':$port';

	internal function encode():Bytes
		return ip.encode(port);

	internal static function decode(bytes:Bytes, offset:Int = 0):SocketAddress
		return new SocketAddress(IpAddress.decode(bytes, offset), bytes.getInt32(offset + 4));
}
