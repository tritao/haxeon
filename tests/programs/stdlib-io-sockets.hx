import haxe.io.Bytes;
import haxe.io.Eof;
import haxe.io.Error;
import sys.net.Host;
import sys.net.Socket;

// haxe.io.Input/Output built on readByte/writeByte, and a loopback sys.net.Socket exchange, give Haxe's results.
class MemoryInput extends haxe.io.Input {
	final bytes:Bytes;
	var position = 0;

	public function new(bytes:Bytes)
		this.bytes = bytes;

	override public function readByte():Int {
		if (position >= bytes.length)
			throw new Eof();
		return bytes.get(position++);
	}
}

class MemoryOutput extends haxe.io.Output {
	public final buffer = new haxe.io.BytesBuffer();

	public function new() {}

	override public function writeByte(c:Int):Void
		buffer.addByte(c);
}

function streams():Int {
	var input = new MemoryInput(Bytes.ofString("first\r\nsecond\nlast"));
	if (input.readLine() != "first" || input.readLine() != "second" || input.readLine() != "last")
		return 1;
	try {
		input.readLine();
		return 2;
	} catch (_:Eof) {}
	var output = new MemoryOutput();
	output.writeInt32(-2);
	output.bigEndian = true;
	output.writeUInt16(0x1234);
	output.writeDouble(1.5);
	output.writeString("ok");
	var written = output.buffer.getBytes();
	if (written.length != 4 + 2 + 8 + 2 || written.get(4) != 0x12 || written.get(5) != 0x34)
		return 3;
	var back = new MemoryInput(written);
	if (back.readInt32() != -2)
		return 4;
	back.bigEndian = true;
	if (back.readUInt16() != 0x1234 || back.readDouble() != 1.5 || back.readString(2) != "ok")
		return 5;
	try {
		output.writeInt8(200);
		return 6;
	} catch (error:Error) {
		if (error != Overflow)
			return 7;
	}
	return 0;
}

function sockets():Int {
	var loopback = new Host("127.0.0.1");
	if (loopback.toString() != "127.0.0.1")
		return 10;
	var server = new Socket();
	server.bind(loopback, 0);
	server.listen(1);
	var port = server.host().port;
	if (port <= 0)
		return 11;
	var client = new Socket();
	client.connect(loopback, port);
	// A pending connection makes the listener ready to read; an idle client is not.
	if (Socket.select([server], [], [], 5.0).read.length != 1 || Socket.select([client], [], [], 0.0).read.length != 0)
		return 16;
	var accepted = server.accept();
	client.output.writeString("hello\n");
	client.output.flush();
	if (accepted.input.readLine() != "hello")
		return 12;
	var reply = Bytes.ofString("pong!");
	accepted.output.writeFullBytes(reply, 0, reply.length);
	var received = Bytes.alloc(5);
	client.input.readFullBytes(received, 0, 5);
	if (received.toString() != "pong!")
		return 13;
	if (accepted.peer().host.toString() != "127.0.0.1" || client.peer().port != port)
		return 14;
	// Nothing to read: a socket that is not blocking says Blocked at once, and so does a read past its timeout.
	accepted.setBlocking(false);
	if (!blocked(() -> accepted.input.readByte()))
		return 17;
	accepted.setBlocking(true);
	accepted.setTimeout(0.05);
	if (!blocked(() -> accepted.input.readByte()))
		return 18;
	client.setFastSend(true);
	client.setFastSend(false);
	// The client's half shutdown is the end of what the accepted side reads; the other half still works.
	client.shutdown(false, true);
	accepted.setTimeout(5);
	try {
		accepted.input.readByte();
		return 19;
	} catch (_:Eof) {}
	accepted.output.writeString("!");
	if (client.input.readByte() != "!".code)
		return 20;
	accepted.close();
	try {
		client.input.readByte();
		return 15;
	} catch (_:Eof) {}
	client.close();
	server.close();
	// Hosts: the IPv4 address in network byte order, as Haxe has it, and the machine's own name.
	if (loopback.ip != 0x0100007F || new Host("localhost").toString() != "127.0.0.1"
		|| Host.localhost().byteLength() == 0)
		return 21;
	return 0;
}

function blocked(read:() -> Void):Bool {
	try {
		read();
		return false;
	} catch (error:haxe.io.Error) {
		return error.match(Blocked);
	}
}

function main():Int {
	var failure = streams();
	if (failure == 0)
		failure = sockets();
	return failure == 0 ? 42 : failure;
}
