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
		var count = Std.int(found.length / NetNatives.ADDRESS);
		if (count == 0)
			return Err(NotFound);
		return Ok([for (index in 0...count) IpAddress.decode(found, index * NetNatives.ADDRESS)]);
	}
}
