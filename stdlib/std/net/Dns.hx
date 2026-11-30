package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import std.net.NetNatives;
/** Names to addresses, as the system resolves them (its hosts file, then DNS). */
class Dns {
	/**
	 * Every address `name` has, in the order the system prefers them; an address written as text is itself. `NotFound`
	 * when the name has none.
	 */
	public static function resolve(name:String):Result<Array<IpAddress>, NetError> {
		var literal = IpAddress.parse(name);
		if (literal != null)
			return Ok([literal]);
		var found = NetNatives.resolve(name);
		if (found == null)
			return Err(NetNatives.lastError());
		var count = (found.length / NetNatives.ADDRESS).toInt();
		if (count == 0)
			return Err(NotFound);
		return Ok([for (index in 0...count) IpAddress.decode(found, index * NetNatives.ADDRESS)]);
	}

	/** The name `ip` resolves back to, as the system looks it up. `NotFound` when it has none. */
	public static function reverse(ip:IpAddress):Result<String, NetError> {
		var name = NetNatives.reverse(ip.encode(0));
		return name == null ? Err(NetNatives.lastError()) : Ok(name);
	}

	/** The name of the machine running the program. */
	public static function hostName():Result<String, NetError> {
		var name = NetNatives.hostName();
		return name == null ? Err(NetNatives.lastError()) : Ok(name);
	}
}
