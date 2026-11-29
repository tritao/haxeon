package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import std.bytes.Bytes;
import std.net.NetNatives;

/** An IP address, IPv4 or IPv6: a value, compared by `equals`, written as `toString` spells it. */
class IpAddress {
	/** 4 or 6. */
	public final family:Int;

	/** The address's 4 or 16 bytes, in network order. */
	final raw:Bytes;

	function new(family:Int, raw:Bytes) {
		this.family = family;
		this.raw = raw;
	}

	/** The address `text` spells: dotted IPv4 (`"127.0.0.1"`) or IPv6 (`"::1"`), or null for anything else. */
	public static function parse(text:String):Null<IpAddress> {
		var out = Bytes.alloc(NetNatives.ADDRESS);
		return NetNatives.parseAddress(text, out) ? decode(out) : null;
	}

	/** The loopback address, `127.0.0.1` or with `v6` `::1`. */
	public static function loopback(v6:Bool = false):IpAddress
		return required(v6 ? "::1" : "127.0.0.1");

	/** The address that binds every interface, `0.0.0.0` or with `v6` `::`. */
	public static function any(v6:Bool = false):IpAddress
		return required(v6 ? "::" : "0.0.0.0");

	/** Whether this is an IPv6 address. */
	public function isV6():Bool
		return family == 6;

	/** Whether this is a loopback address: `127.0.0.0/8` or `::1`. */
	public function isLoopback():Bool {
		if (family == 4)
			return raw.get(0) == 127;
		for (index in 0...15)
			if (raw.get(index) != 0)
				return false;
		return raw.get(15) == 1;
	}

	/** Whether `other` is the same address. */
	public function equals(other:IpAddress):Bool
		return family == other.family && raw.compare(other.raw) == 0;

	/** The address as text: dotted for IPv4, RFC 5952's shortest form for IPv6. */
	public function toString():String
		return NetNatives.formatAddress(encode(0));

	/** The address's byte `index`, in network order. */
	internal function byteAt(index:Int):Int
		return raw.get(index);

	/** The address with `port`, as it crosses to the runtime. */
	internal function encode(port:Int):Bytes {
		var out = Bytes.alloc(NetNatives.ADDRESS);
		out.setInt32(0, family);
		out.setInt32(4, port);
		out.blit(8, raw, 0, raw.length);
		return out;
	}

	/** The address in `bytes` from the runtime, its port aside. */
	internal static function decode(bytes:Bytes, offset:Int = 0):IpAddress {
		var family = bytes.getInt32(offset);
		return new IpAddress(family, bytes.sub(offset + 8, family == 4 ? 4 : 16));
	}

	static function required(text:String):IpAddress {
		var parsed = parse(text);
		if (parsed == null)
			throw new Exception('std.net.IpAddress: the system does not read "$text"');
		return parsed;
	}
}
