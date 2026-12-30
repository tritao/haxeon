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

	/** The handle alone, as `waitReadable` polls it. */
	final polled:Array<Null<SocketHandle>> = [null];

	function new(handle:SocketHandle)
		this.handle = handle;

	/** A listener at `address`, holding up to `backlog` connections not yet accepted. */
	public static function bind(address:SocketAddress, backlog:Int = 128):Result<TcpListener, NetError> {
		if (backlog < 1)
			throw Exception("a listener's backlog must be positive");
		var opened = NetNatives.bind(address.encode(), true, backlog);
		return opened == null ? Err(NetNatives.lastError()) : Ok(TcpListener(opened));
	}

	/** The next connection, waiting for one. */
	public function accept():Result<TcpStream, IoError> {
		var accepted = NetNatives.accept(live());
		return accepted == null ? Err(NetNatives.lastStreamError()) : Ok(TcpStream(accepted));
	}

	/**
	 * Waits up to `timeoutSeconds` (0: not at all; negative, the default: as long as it takes) until a connection is
	 * waiting, so that the next `accept` does not wait: whether one is.
	 */
	public function waitReadable(timeoutSeconds:Float = -1):Result<Bool, IoError>
		return NetNatives.waitReadable(polled, live(), timeoutSeconds);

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
			throw Exception("the TCP listener is closed");
		return held;
	}
}
