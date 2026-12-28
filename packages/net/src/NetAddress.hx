package haxeon.net;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.IoFamily;
import nativekit.ffi.NativeKitIoTypes.NativeIoAddress;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;

/** An IP address and a port: one end of a TCP connection, or where a datagram goes to or came from. */
class NetAddress {
	/** 0 to 65535. */
	public final port:Int;

	/** Never written after it was made: the address as it crosses to NativeKit. */
	final value:NativeIoAddress;

	/** The address as text, once something asked for it. */
	var text:Null<String> = null;

	internal function new(value:NativeIoAddress) {
		this.value = value;
		port = value.get_port();
	}

	/**
	 * The address `host` spells: IPv4 (`"127.0.0.1"`) or IPv6 (`"::1"`, `"fe80::1%eth0"`), or null for anything else. It
	 * does not look names up: see `Dns.resolve`. A port outside 0 to 65535 throws.
	 */
	public static function parse(host:String, port:Int = 0):Null<NetAddress> {
		var parsed = NativeKitIo.nk_io_address_parse(host, checkPort(port, "NetAddress.parse"));
		return parsed.status == NativeResult.Ok ? NetAddress(parsed.out_address) : null;
	}

	/** The address without its port and interface, IPv6 in its shortest form. */
	public function host():String {
		var known = text;
		if (known != null)
			return known;
		var formatted = NativeKitIo.nk_io_address_format(value);
		NativeKitStatus.check(formatted.status, "NetAddress.host", NativeKit.nk_last_error());
		// NativeKit ends it with a NUL.
		return text = formatted.buffer.sub(0, formatted.buffer.length - 1).toString();
	}

	/** Whether this is an IPv6 address. */
	public function isV6():Bool
		return value.get_family() == IoFamily.Ipv6;

	/** The same address with another port; one outside 0 to 65535 throws. */
	public function withPort(port:Int):NetAddress {
		var changed = NativeIoAddress();
		changed.set_family(value.get_family());
		changed.set_scope_id(value.get_scope_id());
		changed.set_bytes_bytes(value.get_bytes_bytes());
		changed.set_port(checkPort(port, "NetAddress.withPort"));
		return NetAddress(changed);
	}

	/** Whether `other` is the same address, port and interface. */
	public function equals(other:NetAddress):Bool
		return port == other.port && value.get_family() == other.value.get_family()
			&& value.get_scope_id() == other.value.get_scope_id()
			&& value.get_bytes_bytes().compare(other.value.get_bytes_bytes()) == 0;

	/** `127.0.0.1:80`, or `[::1]:80` for IPv6. */
	public function toString():String
		return isV6() ? '[${host()}]:$port' : '${host()}:$port';

	internal function nativeValue():NativeIoAddress
		return value;

	/** The address NativeKit reported, or null where it has none. */
	internal static function reported(value:NativeIoAddress):Null<NetAddress>
		return value.get_family() == IoFamily.None ? null : NetAddress(value);

	/** `port`, which throws outside 0 to 65535. */
	internal static function checkPort(port:Int, operation:String):Int {
		if (port < 0 || port > 65535)
			throw BindingError.invalidArgument(operation, 'The port $port is outside 0 to 65535');
		return port;
	}
}
