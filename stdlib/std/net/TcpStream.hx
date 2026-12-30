package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import std.bytes.Bytes;
import std.io.IoError;
import std.io.Reader;
import std.io.Writer;
import std.net.NetNatives;
import std.net.NetNatives.SocketHandle;

/**
 * A TCP connection: a `Reader` and a `Writer` both, made by `connect` or a listener's `accept`. Opening fails with a
 * `NetError`; once open, a read or a write fails as every stream does, with an `IoError`: `Closed` when the peer reset
 * the connection, `TimedOut` past a timeout (`setReadTimeout`, `setWriteTimeout`; none by default). A read answers 0
 * once the peer has shut its side down. Using a closed stream throws; `close` it when done, or bind it `scoped`.
 */
class TcpStream implements Reader implements Writer implements Disposable {
	var handle:Null<SocketHandle>;

	/** The handle alone, as `waitReadable` polls it. */
	final polled:Array<Null<SocketHandle>> = [null];

	internal function new(handle:SocketHandle)
		this.handle = handle;

	/** A connection to `address`, waiting up to `timeoutSeconds` (negative: as long as the system does). */
	public static function connect(address:SocketAddress, timeoutSeconds:Float = -1):Result<TcpStream, NetError> {
		var opened = NetNatives.connect(address.encode(), NetNatives.milliseconds(timeoutSeconds));
		return opened == null ? Err(NetNatives.lastError()) : Ok(TcpStream(opened));
	}

	/**
	 * A connection to `port` on the host `name`: each address it resolves to in turn, until one answers, waiting up to
	 * `timeoutSeconds` for each. The last address's failure when none does.
	 */
	public static function connectTo(name:String, port:Int, timeoutSeconds:Float = -1):Result<TcpStream, NetError> {
		var addresses = try Dns.resolve(name);
		var failure:NetError = NotFound;
		for (ip in addresses)
			switch connect(SocketAddress(ip, port), timeoutSeconds) {
				case Ok(stream):
					return Ok(stream);
				case Err(error):
					failure = error;
			}
		return Err(failure);
	}

	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, IoError> {
		var got = NetNatives.receive(live(), buffer, offset, length);
		return got < 0 ? Err(NetNatives.lastStreamError()) : Ok(got);
	}

	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError>
		return NetNatives.send(live(), buffer, offset, length) ? Ok() : Err(NetNatives.lastStreamError());

	/** How long a read waits for data before it fails with `TimedOut`: `seconds`, or with 0 as long as it takes. */
	public function setReadTimeout(seconds:Float):Result<Void, IoError>
		return timeout(true, seconds);

	/** How long a write waits for room before it fails with `TimedOut`: `seconds`, or with 0 as long as it takes. */
	public function setWriteTimeout(seconds:Float):Result<Void, IoError>
		return timeout(false, seconds);

	/**
	 * Waits up to `timeoutSeconds` (0: not at all; negative, the default: as long as it takes) until the connection has
	 * something to read, data or the peer's shutdown, so that the next `read` does not wait: whether it has.
	 */
	public function waitReadable(timeoutSeconds:Float = -1):Result<Bool, IoError>
		return NetNatives.waitReadable(polled, live(), timeoutSeconds);

	/** Ends a direction of the connection (`Shutdown`); the other goes on. */
	public function shutdown(how:Shutdown):Result<Void, IoError>
		return NetNatives.shutdown(live(), how.getIndex()) ? Ok() : Err(NetNatives.lastStreamError());

	/** The address this end of the connection has. */
	public function localAddress():Result<SocketAddress, IoError>
		return addressOf(false);

	/** The address of the peer. */
	public function peerAddress():Result<SocketAddress, IoError>
		return addressOf(true);

	/** Whether `close` has been called. */
	public function isClosed():Bool
		return handle == null;

	/** Closes the connection; the stream cannot be used afterwards, and closing it again does nothing. */
	public function close():Result<Void, IoError> {
		var held = handle;
		handle = null;
		return held == null || NetNatives.close(held) ? Ok() : Err(NetNatives.lastStreamError());
	}

	/** Closes the connection, as `close` does, without its answer. */
	public function dispose():Void
		_ = close();

	function timeout(receive:Bool, seconds:Float):Result<Void, IoError> {
		if (seconds < 0)
			throw Exception("a timeout cannot be negative");
		return NetNatives.setTimeout(live(), receive, NetNatives.milliseconds(seconds))
			? Ok() : Err(NetNatives.lastStreamError());
	}

	function addressOf(peer:Bool):Result<SocketAddress, IoError> {
		var out = Bytes.alloc(NetNatives.ADDRESS);
		return NetNatives.address(live(), peer, out)
			? Ok(SocketAddress.decode(out)) : Err(NetNatives.lastStreamError());
	}

	function live():SocketHandle {
		var held = handle;
		if (held == null)
			throw Exception("the TCP stream is closed");
		return held;
	}
}
