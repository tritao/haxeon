package sys.net;

import haxe.io.Bytes;
import haxe.io.Eof;
import haxe.io.Error;

#if !wasm
import std.io.IoError;
import std.net.NetNatives;
import std.net.NetNatives.SocketHandle;
import std.net.SocketAddress;

/** Throws for a read or a write that failed: one that would block or timed out is `Blocked`, as Haxe's is; any other is the end. */
@:noWarning("throw-non-exception")
internal function failed(error:IoError):Void
	switch error {
		case TimedOut:
			throw new haxe.io.IoException(Error.Blocked);
		case _:
			throw new Eof();
	}

/** What a socket receives. A closed connection is the end of the input. */
@:noWarning("throw-non-exception")
private class SocketInput extends haxe.io.Input {
	final socket:Socket;
	final single = Bytes.alloc(1);

	public function new(socket:Socket)
		this.socket = socket;

	override public function readByte():Int {
		var got = NetNatives.receive(socket.live(), single, 0, 1);
		if (got < 0)
			failed(NetNatives.lastStreamError());
		if (got == 0)
			throw new Eof();
		return single.get(0);
	}

	override public function readBytes(s:Bytes, pos:Int, len:Int):Int {
		if (pos < 0 || len < 0 || pos > s.length - len)
			throw new haxe.io.IoException(Error.OutsideBounds);
		if (len == 0)
			return 0;
		var count = NetNatives.receive(socket.live(), s, pos, len);
		if (count < 0)
			failed(NetNatives.lastStreamError());
		if (count == 0)
			throw new Eof();
		return count;
	}
}

/** What a socket sends. */
@:noWarning("throw-non-exception")
private class SocketOutput extends haxe.io.Output {
	final socket:Socket;
	final single = Bytes.alloc(1);

	public function new(socket:Socket)
		this.socket = socket;

	override public function writeByte(c:Int):Void {
		single.set(0, c);
		if (!NetNatives.send(socket.live(), single, 0, 1))
			failed(NetNatives.lastStreamError());
	}

	override public function writeBytes(s:Bytes, pos:Int, len:Int):Int {
		if (pos < 0 || len < 0 || pos > s.length - len)
			throw new haxe.io.IoException(Error.OutsideBounds);
		if (!NetNatives.send(socket.live(), s, pos, len))
			failed(NetNatives.lastStreamError());
		return len;
	}
}
#end

/**
 * A TCP socket, as in Haxe's sys.net.Socket (without `waitForRead`), over `std.net`'s sockets: an IPv4 socket, opened
 * when it is first used, then bound and listened on, or connected, with its options set at any point as Haxe's are.
 */
@:noWarning("throw-non-exception")
class Socket {
	#if !wasm
	var handle:Null<SocketHandle> = null;

	/** The socket's handle alone, which `readable` polls: made with the socket, so that polling allocates nothing. */
	final polled:Array<Null<SocketHandle>> = [null];
	#end

	/**
	 * What the peer sends, to read. Reading blocks unless the socket is not blocking, when it throws
	 * `haxe.io.Error.Blocked`.
	 */
	@:nullSafety(Off) public var input(default, null):haxe.io.Input;

	/** What to send the peer, to write. */
	@:nullSafety(Off) public var output(default, null):haxe.io.Output;

	/** Free for the program's own use. */
	public var custom:Dynamic;

	/** A new TCP socket, as Haxe's `new Socket()`. */
	public function new() {
		#if wasm
		throw new Exception("Sockets are not available on Wasm");
		#else
		input = new SocketInput(this);
		output = new SocketOutput(this);
		#end
	}

	/** Closes the socket, and its connection. */
	public function close():Void {
		#if !wasm
		var held = handle;
		if (held != null)
			NetNatives.close(held);
		#end
	}

	/** Everything the peer sends until it closes, as a String. */
	public function read():String
		return input.readAll().toString();

	/** Sends `content`, in UTF-8. */
	public function write(content:String):Void
		output.writeString(content);

	/** Connects to `port` of `host`. Throws when it cannot. */
	public function connect(host:Host, port:Int):Void {
		#if !wasm
		if (!NetNatives.connectSocket(live(), new SocketAddress(host.address, port).encode(), -1))
			throw new Exception('Failed to connect on ${host.toString()}:$port');
		#end
	}

	/**
	 * Makes a bound socket accept connections, with up to `connections` waiting to be accepted. Throws when it cannot.
	 */
	public function listen(connections:Int):Void {
		#if !wasm
		if (!NetNatives.listen(live(), connections))
			throw new Exception("listen() failure");
		#end
	}

	/**
	 * Ends the reading side, the writing side, or both, of the connection, which stays open until `close`. Throws when
	 * it cannot.
	 */
	public function shutdown(read:Bool, write:Bool):Void {
		#if !wasm
		if ((read || write) && !NetNatives.shutdown(live(), read && write ? 2 : read ? 0 : 1))
			throw new Exception("shutdown() failure");
		#end
	}

	/** Binds the socket to `port` of the local address `host`, to `listen` on. Throws when it cannot. */
	public function bind(host:Host, port:Int):Void {
		#if !wasm
		if (!NetNatives.bindSocket(live(), new SocketAddress(host.address, port).encode(), true))
			throw new Exception('Cannot bind socket on ${host.toString()}:$port');
		#end
	}

	/** Waits for a connection to the listening socket and returns a socket for it. Throws when it cannot. */
	public function accept():Socket {
		#if wasm
		throw new Exception("Sockets are not available on Wasm");
		#else
		var accepted = NetNatives.accept(live());
		if (accepted == null)
			throw new Exception("accept() failure");
		var socket = new Socket();
		socket.handle = accepted;
		return socket;
		#end
	}

	/** The address and port of the other end of the connection. */
	public function peer():{host:Host, port:Int} {
		#if wasm
		throw new Exception("Sockets are not available on Wasm");
		#else
		return addressOf(true);
		#end
	}

	/** The local address and port the socket is bound to. */
	public function host():{host:Host, port:Int} {
		#if wasm
		throw new Exception("Sockets are not available on Wasm");
		#else
		return addressOf(false);
		#end
	}

	/** Makes reads and writes fail after waiting `timeout` seconds. Throws when it cannot. */
	public function setTimeout(timeout:Float):Void {
		#if !wasm
		var milliseconds = NetNatives.milliseconds(timeout);
		if (!NetNatives.setTimeout(live(), true, milliseconds) || !NetNatives.setTimeout(live(), false, milliseconds))
			throw new Exception("setTimeout() failure");
		#end
	}

	/**
	 * Whether reads, writes, `connect` and `accept` wait; without, one that would wait throws `haxe.io.Error.Blocked`.
	 * Throws when it cannot.
	 */
	public function setBlocking(blocking:Bool):Void {
		#if !wasm
		if (!NetNatives.setBlocking(live(), blocking))
			throw new Exception("setBlocking() failure");
		#end
	}

	/**
	 * Waits up to `timeoutSeconds` (0: not at all) until the socket has something to read, data or its peer's close: whether it
	 * has. Unlike `select` it allocates nothing, so a loop can poll a connection with it while other threads allocate. Not in
	 * Haxe's API. Throws when it cannot wait.
	 */
	public function readable(timeoutSeconds:Float):Bool {
		#if wasm
		throw new Exception("Sockets are not available on Wasm");
		#else
		polled[0] = live();
		if (!NetNatives.poll(polled, null, null, NetNatives.milliseconds(timeoutSeconds)))
			throw new Exception("readable() failure");
		return polled[0] != null;
		#end
	}

	/**
	 * The sockets of each list that are ready to read, to write, or have an exceptional condition, as Haxe's: waits up to
	 * `timeout` seconds, or until one is ready without a timeout.
	 */
	public static function select(read:Array<Socket>, write:Array<Socket>, others:Array<Socket>,
			?timeout:Float):{
				read:Array<Socket>,
				write:Array<Socket>,
				others:Array<Socket>
			} {
		#if wasm
		throw new Exception("Sockets are not available on Wasm");
		#else
		var readHandles = handlesOf(read), writeHandles = handlesOf(write), otherHandles = handlesOf(others);
		if (!NetNatives.poll(readHandles, writeHandles, otherHandles,
			timeout == null ? -1 : NetNatives.milliseconds(timeout)))
			throw new Exception("select() failure");
		return {read: ready(read, readHandles), write: ready(write, writeHandles), others: ready(others, otherHandles)};
		#end
	}

	#if !wasm
	/** The socket's handle, opened as an IPv4 TCP socket the first time it is needed. */
	internal function live():SocketHandle {
		var held = handle;
		if (held == null) {
			held = NetNatives.open(4, true);
			if (held == null)
				throw new Exception("Socket creation failed");
			handle = held;
		}
		return held;
	}

	function addressOf(peer:Bool):{host:Host, port:Int} {
		var out = Bytes.alloc(NetNatives.ADDRESS);
		if (!NetNatives.address(live(), peer, out))
			throw new Exception(peer ? "peer() failure" : "host() failure");
		var address = SocketAddress.decode(out);
		return {host: Host.ofAddress(address.ip), port: address.port};
	}

	static function handlesOf(sockets:Null<Array<Socket>>):Array<Null<SocketHandle>> {
		var handles:Array<Null<SocketHandle>> = [];
		if (sockets != null)
			for (socket in sockets)
				handles.push(socket.live());
		return handles;
	}

	/** The sockets whose handles the poll kept, in the order it left them (ready ones first, then a null). */
	static function ready(sockets:Null<Array<Socket>>, handles:Array<Null<SocketHandle>>):Array<Socket> {
		var result:Array<Socket> = [];
		if (sockets == null)
			return result;
		for (handle in handles) {
			if (handle == null)
				break;
			for (socket in sockets)
				if (socket.handle == handle) {
					result.push(socket);
					break;
				}
		}
		return result;
	}
	#end

	/** Whether small writes are sent at once, without waiting to join them (TCP_NODELAY). Throws when it cannot. */
	public function setFastSend(fast:Bool):Void {
		#if !wasm
		if (!NetNatives.setNoDelay(live(), fast))
			throw new Exception("setFastSend() failure");
		#end
	}
}
