package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import std.bytes.Bytes;
import std.io.IoError;
import std.net.NetNatives;
import std.net.NetNatives.SocketHandle;

/**
 * A socket listening for TCP connections at an address, which `accept` takes one at a time. Binding port 0 picks a free
 * port, which `localAddress` reports. Using a closed listener throws; `close` it when done, or bind it `scoped`.
 */
class TcpListener implements Disposable {
	var handle:Null<SocketHandle>;

	function new(handle:SocketHandle)
		this.handle = handle;

	/** A listener at `address`, holding up to `backlog` connections not yet accepted. */
	public static function bind(address:SocketAddress, backlog:Int = 128):Result<TcpListener, NetError> {
		if (backlog < 1)
			throw new Exception("std.net.TcpListener: the backlog must be positive");
		var opened = NetNatives.bind(address.encode(), true, backlog);
		return opened == null ? Err(NetNatives.lastError()) : Ok(new TcpListener(opened));
	}

	/** The next connection, waiting for one. */
	public function accept():Result<TcpStream, IoError> {
		var accepted = NetNatives.accept(live());
		return accepted == null ? Err(NetNatives.lastStreamError()) : Ok(new TcpStream(accepted));
	}

	/** The address the listener has: the port it was given, or the one the system picked for port 0. */
	public function localAddress():Result<SocketAddress, IoError> {
		var out = Bytes.alloc(NetNatives.ADDRESS);
		return NetNatives.address(live(), false, out)
			? Ok(SocketAddress.decode(out)) : Err(NetNatives.lastStreamError());
	}

	/** Whether `close` has been called. */
	public function isClosed():Bool
		return handle == null;

	/** Stops listening; closing it again does nothing. */
	public function close():Result<Void, IoError> {
		var held = handle;
		handle = null;
		return held == null || NetNatives.close(held) ? Ok() : Err(NetNatives.lastStreamError());
	}

	/** Stops listening, as `close` does, without its answer. */
	public function dispose():Void
		_ = close();

	function live():SocketHandle {
		var held = handle;
		if (held == null)
			throw new Exception("std.net.TcpListener is closed");
		return held;
	}
}
