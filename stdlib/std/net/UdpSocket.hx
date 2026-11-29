package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
import std.bytes.Bytes;
import std.io.IoError;
import std.net.NetNatives;
import std.net.NetNatives.SocketHandle;

/** A datagram `UdpSocket.receiveFrom` took: how many bytes it put in the buffer, and who sent it. */
typedef Datagram = {
	final length:Int;
	final from:SocketAddress;
}

/**
 * A UDP socket: datagrams sent to an address and received from any (`sendTo`, `receiveFrom`), or, once `connect`ed,
 * to and from one peer (`send`, `receive`). A datagram longer than the buffer is cut to it. Datagrams are not a stream:
 * each arrives whole or not at all, in any order. Using a closed socket throws; `close` it when done, or bind it `scoped`.
 */
class UdpSocket implements Disposable {
	var handle:Null<SocketHandle>;

	function new(handle:SocketHandle)
		this.handle = handle;

	/** A socket bound to `address`; port 0 picks a free port, which `localAddress` reports. */
	public static function bind(address:SocketAddress):Result<UdpSocket, NetError> {
		var opened = NetNatives.bind(address.encode(), false, 0);
		return opened == null ? Err(NetNatives.lastError()) : Ok(new UdpSocket(opened));
	}

	/** Sends `length` bytes of `buffer` from `offset` (by default all of it) as one datagram to `to`. */
	public function sendTo(buffer:Bytes, to:SocketAddress, offset:Int = 0, length:Int = -1):Result<Void, IoError> {
		var count = length < 0 ? buffer.length - offset : length;
		NetNatives.checkRange(buffer, offset, count, "std.net.UdpSocket");
		return NetNatives.sendTo(live(), buffer, offset, count, to.encode()) ? Ok() : Err(NetNatives.lastStreamError());
	}

	/** The next datagram, into `buffer` from `offset` (by default to its end), waiting for one. */
	public function receiveFrom(buffer:Bytes, offset:Int = 0, length:Int = -1):Result<Datagram, IoError> {
		var count = length < 0 ? buffer.length - offset : length;
		NetNatives.checkRange(buffer, offset, count, "std.net.UdpSocket");
		var from = Bytes.alloc(NetNatives.ADDRESS);
		var got = NetNatives.receiveFrom(live(), buffer, offset, count, from);
		return got < 0 ? Err(NetNatives.lastStreamError()) : Ok({length: got, from: SocketAddress.decode(from)});
	}

	/** Fixes the socket's peer: `send` goes to it, and only its datagrams are received. */
	public function connect(peer:SocketAddress):Result<Void, IoError>
		return NetNatives.connectDatagrams(live(), peer.encode()) ? Ok() : Err(NetNatives.lastStreamError());

	/** Sends one datagram to the peer `connect` fixed. */
	public function send(buffer:Bytes, offset:Int = 0, length:Int = -1):Result<Void, IoError> {
		var count = length < 0 ? buffer.length - offset : length;
		NetNatives.checkRange(buffer, offset, count, "std.net.UdpSocket");
		return NetNatives.send(live(), buffer, offset, count) ? Ok() : Err(NetNatives.lastStreamError());
	}

	/** The next datagram from the peer `connect` fixed: how many bytes it put in `buffer`. */
	public function receive(buffer:Bytes, offset:Int = 0, length:Int = -1):Result<Int, IoError> {
		var count = length < 0 ? buffer.length - offset : length;
		NetNatives.checkRange(buffer, offset, count, "std.net.UdpSocket");
		var got = NetNatives.receive(live(), buffer, offset, count);
		return got < 0 ? Err(NetNatives.lastStreamError()) : Ok(got);
	}

	/** How long a receive waits before it fails with `TimedOut`: `seconds`, or with 0 as long as it takes. */
	public function setReadTimeout(seconds:Float):Result<Void, IoError> {
		if (seconds < 0)
			throw new Exception("std.net.UdpSocket: a timeout cannot be negative");
		return NetNatives.setTimeout(live(), true, NetNatives.milliseconds(seconds))
			? Ok() : Err(NetNatives.lastStreamError());
	}

	/** The address the socket has. */
	public function localAddress():Result<SocketAddress, IoError> {
		var out = Bytes.alloc(NetNatives.ADDRESS);
		return NetNatives.address(live(), false, out)
			? Ok(SocketAddress.decode(out)) : Err(NetNatives.lastStreamError());
	}

	/** Whether `close` has been called. */
	public function isClosed():Bool
		return handle == null;

	/** Closes the socket; closing it again does nothing. */
	public function close():Result<Void, IoError> {
		var held = handle;
		handle = null;
		return held == null || NetNatives.close(held) ? Ok() : Err(NetNatives.lastStreamError());
	}

	/** Closes the socket, as `close` does, without its answer. */
	public function dispose():Void
		_ = close();

	function live():SocketHandle {
		var held = handle;
		if (held == null)
			throw new Exception("std.net.UdpSocket is closed");
		return held;
	}
}
