package sys.net;

#if !wasm
import std.net.Dns;
import std.net.IpAddress;
#end

/** An IPv4 host, as in Haxe: its name and the address it resolves to (over `std.net`). */
@:noWarning("throw-non-exception")
class Host {
	/** The name the host was made with. */
	public var host(default, null):String;

	/** The IPv4 address, in network byte order. */
	public var ip(default, null):Int;

	#if !wasm
	/** The address, as `std.net` has it. */
	internal final address:IpAddress;
	#end

	/** Resolves `name`, a host name or a dotted address, to its first IPv4 address; throws when it has none. */
	public function new(name:String) {
		#if wasm
		host = name;
		ip = 0;
		throw new Exception("Hosts are not available on Wasm");
		#else
		host = name;
		var found:Null<IpAddress> = null;
		switch Dns.resolve(name) {
			case Ok(addresses):
				for (candidate in addresses)
					if (found == null && !candidate.isV6())
						found = candidate;
			case Err(_):
		}
		if (found == null)
			throw new Exception('Unresolved host $name');
		address = found;
		ip = found.byteAt(0) | (found.byteAt(1) << 8) | (found.byteAt(2) << 16) | (found.byteAt(3) << 24);
		#end
	}

	#if !wasm
	/** The host for an address a socket reports, named by the address: resolving a dotted address only parses it. */
	internal static function ofAddress(address:IpAddress):Host
		return new Host(address.toString());
	#end

	/** The address in dotted form. */
	public function toString():String {
		#if wasm
		return host;
		#else
		return address.toString();
		#end
	}

	/** The name the address resolves back to. */
	public function reverse():String {
		#if wasm
		throw new Exception("Hosts are not available on Wasm");
		#else
		return switch Dns.reverse(address) {
			case Ok(name): name;
			case Err(_): throw new Exception('No name for ${toString()}');
		}
		#end
	}

	/** The name of the machine running the program. */
	public static function localhost():String {
		#if wasm
		throw new Exception("Hosts are not available on Wasm");
		#else
		return switch Dns.hostName() {
			case Ok(name): name;
			case Err(_): throw new Exception("No local host name");
		}
		#end
	}
}
