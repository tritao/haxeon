package editor.debug;

import std.bytes.Bytes;
import haxe.io.BytesInput;
import haxe.io.Eof;
import haxe.io.Input;
import std.net.IpAddress;
import std.net.Shutdown;
import std.net.SocketAddress;
import std.net.TcpStream;
import std.thread.AtomicInt;
import std.thread.Thread;

/** A stream's bytes as a buffered `haxe.io.Input`, whose end or failure is an `Eof`. */
private class StreamInput extends Input {
	final stream:TcpStream;
	final buffer = Bytes.alloc(65536);
	var position = 0;
	var length = 0;

	public function new(stream:TcpStream)
		this.stream = stream;

	override public function readByte():Int {
		if (position == length)
			fill();
		return buffer.get(position++);
	}

	override public function readBytes(target:Bytes, offset:Int, count:Int):Int {
		if (position == length)
			fill();
		var taken = length - position < count ? length - position : count;
		target.blit(offset, buffer, position, taken);
		position += taken;
		return taken;
	}

	/** What was received and not read yet. */
	public function rest():Bytes
		return buffer.sub(position, length - position);

	function fill():Void {
		length = switch stream.read(buffer) {
			case Ok(count): count;
			case Err(_): 0;
		}
		position = 0;
		if (length == 0)
			throw new Eof();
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
	final input:StreamInput;
	var received = Bytes.alloc(0);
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
	public function handshake(read:Input->Bool):Bool {
		_ = stream.setReadTimeout(READ_SECONDS);
		var accepted = try read(input) catch (_:Eof) false;
		_ = stream.setReadTimeout(0);
		return accepted;
	}

	/**
	 * Has `consume` read each frame that arrives from now on, on the loop. It throws `Eof` on a frame not yet whole, before it
	 * changes anything, and is called again with more of it.
	 */
	public function receive(@:escaping consume:BytesInput->Void):Void {
		waiting.increment();
		append(input.rest(), consume);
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

	function append(bytes:Bytes, @:escaping consume:BytesInput->Void):Void {
		var last = waiting.decrement() == 0;
		if (closed)
			return;
		var merged = Bytes.alloc(received.length + bytes.length);
		merged.blit(0, received, 0, received.length);
		merged.blit(received.length, bytes, 0, bytes.length);
		received = merged;
		if (!last)
			return;
		while (received.length > 0 && !closed) {
			var frame = new BytesInput(received);
			try
				consume(frame)
			catch (_:Eof)
				return;
			received = received.sub(frame.position, received.length - frame.position);
		}
	}
}
