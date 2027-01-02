package editor.debug;

import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.EndOfBytes;
import std.net.IpAddress;
import std.net.Shutdown;
import std.net.SocketAddress;
import std.net.TcpStream;
import std.thread.AtomicInt;
import std.thread.Thread;

/** A view over `bytes[offset ... offset + length]` with no copy. */
private class SliceReader extends BytesReader {
	public function new(bytes:Bytes, offset:Int, length:Int) {
		super(bytes, offset);
		end = offset + length;
	}
}

/** A stream's bytes as a buffered `BytesReader`, whose end or failure is an `EndOfBytes`. */
private class StreamInput extends BytesReader {
	static inline final CHUNK = 65536;

	final stream:TcpStream;

	public function new(stream:TcpStream) {
		super(Bytes.alloc(CHUNK));
		this.stream = stream;
		end = 0;
	}

	/** What was received and not read yet. */
	public function rest():Bytes
		return bytes.sub(at, end - at);

	/** Receives until `count` bytes are unread, keeping them at the start of the buffer. */
	override function refill(count:Int):Void {
		var kept = end - at,
			next = count > bytes.length ? Bytes.alloc(count) : bytes;
		next.blit(0, bytes, at, kept);
		bytes = next;
		at = 0;
		end = kept;
		while (end < count) {
			var received = switch stream.read(bytes, end, bytes.length - end) {
				case Ok(taken): taken;
				case Err(_): 0;
			}
			if (received == 0)
				throw new EndOfBytes();
			end += received;
		}
	}
}

/**
 * The connection to the VM's debug port (docs/internals/HLD3_DEBUG_PROTOCOL.md). The mapping it starts with is read at once, as
 * the VM sends it on connecting; the frames after it arrive while the program runs, so a thread receives them and the adapter's
 * loop consumes them.
 */
class SocketConnection {
	/** How long the VM may take to send what it owes. */
	static inline final READ_SECONDS = 10.0;

	final loop:AdapterLoop;
	final stream:TcpStream;
	var input:Null<StreamInput>;
	var received = Bytes.alloc(0);
	var receivedLength = 0;
	final pendingChunks:Array<Bytes> = [];
	var pendingLength = 0;
	/** The chunks received that the loop has not appended yet: a large frame is read once, not again for each of its chunks. */
	final waiting = new AtomicInt(0);
	var closed = false;

	/** A connection to `port` of this machine, or null when nothing accepts one. */
	public static function open(loop:AdapterLoop, port:Int):Null<SocketConnection>
		return switch TcpStream.connect(new SocketAddress(IpAddress.loopback(), port), 1) {
			case Ok(stream): new SocketConnection(loop, stream);
			case Err(_): null;
		}

	function new(loop:AdapterLoop, stream:TcpStream) {
		this.loop = loop;
		this.stream = stream;
		input = new StreamInput(stream);
	}

	/** Whether `read` accepts what the peer sends first; not when it sends too little of it in time. */
	public function handshake(read:BytesReader->Bool):Bool {
		var handshakeInput = input;
		if (handshakeInput == null)
			return false;
		_ = stream.setReadTimeout(READ_SECONDS);
		var accepted = try read(handshakeInput) catch (_:EndOfBytes) false;
		_ = stream.setReadTimeout(0);
		return accepted;
	}

	/**
	 * Has `consume` read each frame that arrives from now on, on the loop. It throws `EndOfBytes` on a frame not yet whole, before it
	 * changes anything, and is called again with more of it.
	 */
	public function receive(@:escaping consume:BytesReader->Void):Void {
		var leftover = input == null ? Bytes.alloc(0) : input.rest();
		input = null;
		waiting.increment();
		append(leftover, consume);
		Thread.spawn("adapter.debug", () -> {
			var chunk = Bytes.alloc(65536);
			while (true) {
				var count = switch stream.read(chunk) {
					case Ok(count): count;
					case Err(_): 0;
				}
				if (count == 0)
					break;
				var bytes = chunk.sub(0, count);
				waiting.increment();
				loop.post(() -> append(bytes, consume));
			}
			loop.post(() -> {
				closed = true;
				stream.dispose();
			});
		});
	}

	public function send(bytes:Bytes):Void
		if (!closed)
			_ = stream.write(bytes);

	/** Ends the connection; the loop disposes of it once the thread receiving from it has stopped. */
	public function close():Void {
		if (closed)
			return;
		closed = true;
		_ = stream.shutdown(Both);
	}

	function append(bytes:Bytes, @:escaping consume:BytesReader->Void):Void {
		var last = waiting.decrement() == 0;
		if (closed)
			return;
		if (bytes.length > 0) {
			pendingChunks.push(bytes);
			pendingLength += bytes.length;
		}
		if (!last)
			return;
		if (pendingLength > 0) {
			var needed = receivedLength + pendingLength;
			if (needed > received.length) {
				var capacity = received.length == 0 ? 65536 : received.length;
				while (capacity < needed)
					capacity = capacity < (1 << 29) ? capacity << 1 : needed;
				var grown = Bytes.alloc(capacity);
				if (receivedLength > 0)
					grown.blit(0, received, 0, receivedLength);
				received = grown;
			}
			for (chunk in pendingChunks) {
				received.blit(receivedLength, chunk, 0, chunk.length);
				receivedLength += chunk.length;
			}
			pendingChunks.truncate(0);
			pendingLength = 0;
		}
		var offset = 0;
		while (offset < receivedLength && !closed) {
			var frame = new SliceReader(received, offset, receivedLength - offset);
			try
				consume(frame)
			catch (_:EndOfBytes)
				break;
			offset = frame.position;
		}
		if (offset == receivedLength) {
			received = Bytes.alloc(0);
			receivedLength = 0;
		} else if (offset > 0) {
			var remaining = receivedLength - offset;
			received.blit(0, received, offset, remaining);
			receivedLength = remaining;
		}
	}
}
