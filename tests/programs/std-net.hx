import std.bytes.Bytes;
import std.io.BufferedReader;
import std.io.IoError;
import std.net.Dns;
import std.net.IpAddress;
import std.net.NetError;
import std.net.SocketAddress;
import std.net.TcpListener;
import std.net.TcpStream;
import std.net.UdpSocket;
import std.thread.Thread;

// std.net over loopback: addresses parsed and written, a name resolved, a TCP connection read and written as the
// Reader and Writer it is from both ends, a refused connection, a read timeout, a peer's shutdown read as the end, and
// UDP datagrams; IPv6 too where the host has it.

/** Echoes each line a connection sends, in upper case, until the client shuts its side down. */
function serve(listener:TcpListener):Int {
	var accepted = listener.accept().unwrap();
	var lines = new BufferedReader(accepted), count = 0;
	while (true) {
		var line = lines.readLine().unwrap();
		if (line == null)
			break;
		accepted.writeText(line.toUpperCase() + "\n").unwrap();
		count++;
	}
	accepted.close().unwrap();
	return count;
}

function echoes(ip:IpAddress):Int {
	// Not scoped: the server's thread holds it, and it is closed once that thread has joined.
	var listener = TcpListener.bind(new SocketAddress(ip, 0)).unwrap();
	var bound = listener.localAddress().unwrap();
	if (bound.port == 0 || !bound.ip.equals(ip))
		return 1;
	var server = Thread.spawn("std-net.echo", () -> serve(listener));
	scoped var client = TcpStream.connect(bound, 5).unwrap();
	if (!client.peerAddress().unwrap().equals(bound))
		return 2;
	client.writeText("one\ntwo\n").unwrap();
	var replies = new BufferedReader(client);
	if (replies.readLine().unwrap() != "ONE" || replies.readLine().unwrap() != "TWO")
		return 3;
	client.shutdown(Write).unwrap();
	// The server closes once it has read the end: what is left reads as the end.
	if (replies.readLine().unwrap() != null || server.join() != 2)
		return 4;
	listener.close().unwrap();
	return 0;
}

function main():Int {
	// Addresses.
	var v4 = IpAddress.parse("127.0.0.1"), v6 = IpAddress.parse("0:0:0:0:0:0:0:1");
	if (v4 == null || v6 == null || IpAddress.parse("not an address") != null || IpAddress.parse("1.2.3") != null)
		return 10;
	if (v6.toString() != "::1" || !v6.isLoopback() || !v4.isLoopback() || !v6.isV6() || v4.isV6())
		return 11;
	if (new SocketAddress(v6, 80).toString() != "[::1]:80" || new SocketAddress(v4, 80).toString() != "127.0.0.1:80")
		return 12;
	if (IpAddress.parse("::ffff:1.2.3.4")?.toString() != "::ffff:1.2.3.4" || !IpAddress.loopback().equals(v4))
		return 13;
	// Names.
	var resolved = Dns.resolve("localhost").unwrap();
	if (resolved.length == 0 || !resolved[0].isLoopback())
		return 14;
	if (Dns.resolve("127.0.0.1").unwrap()[0].toString() != "127.0.0.1")
		return 15;
	switch Dns.resolve("no-such-host.invalid") {
		case Err(NotFound), Err(Io(_, _)):
		case _: return 16;
	}

	// TCP, both ends, over IPv4 and, where the host has it, IPv6.
	var failed = echoes(IpAddress.loopback());
	if (failed != 0)
		return 20 + failed;
	switch TcpListener.bind(new SocketAddress(IpAddress.loopback(true), 0)) {
		case Ok(listener):
			listener.close().unwrap();
			var failedV6 = echoes(IpAddress.loopback(true));
			if (failedV6 != 0)
				return 30 + failedV6;
		case Err(Unsupported), Err(AddressNotAvailable):
		case Err(error):
			return 39;
	}

	// Nothing listens on a port a listener just gave up: refused.
	var closed = TcpListener.bind(new SocketAddress(IpAddress.loopback(), 0)).unwrap();
	var port = closed.localAddress().unwrap().port;
	closed.close().unwrap();
	switch TcpStream.connect(new SocketAddress(IpAddress.loopback(), port), 5) {
		case Err(ConnectionRefused):
		case _: return 40;
	}
	// A read with nothing to read times out.
	scoped var quiet = TcpListener.bind(new SocketAddress(IpAddress.loopback(), 0)).unwrap();
	scoped var waiting = TcpStream.connect(quiet.localAddress().unwrap(), 5).unwrap();
	// Readability: nothing has come, then a connection waits to be accepted.
	if (waiting.waitReadable(0).unwrap() || !quiet.waitReadable(5).unwrap())
		return 44;
	waiting.setReadTimeout(0.05).unwrap();
	switch waiting.read(Bytes.alloc(4)) {
		case Err(TimedOut):
		case _: return 41;
	}
	scoped var accepted = quiet.accept().unwrap();
	accepted.write(Bytes.ofString("x")).unwrap();
	if (!waiting.waitReadable(5).unwrap())
		return 45;
	// A connection to a name.
	switch TcpStream.connectTo("localhost", quiet.localAddress().unwrap().port, 5) {
		case Ok(named):
			named.close().unwrap();
		case Err(_):
			return 43;
	}

	// UDP: a datagram there and back.
	scoped var left = UdpSocket.bind(new SocketAddress(IpAddress.loopback(), 0)).unwrap();
	scoped var right = UdpSocket.bind(new SocketAddress(IpAddress.loopback(), 0)).unwrap();
	left.sendTo(Bytes.ofString("ping"), right.localAddress().unwrap()).unwrap();
	var buffer = Bytes.alloc(16);
	var datagram = right.receiveFrom(buffer).unwrap();
	if (buffer.getString(0, datagram.length) != "ping" || !datagram.from.equals(left.localAddress().unwrap()))
		return 50;
	right.connect(datagram.from).unwrap();
	right.send(Bytes.ofString("pong")).unwrap();
	var got = left.receiveFrom(buffer).unwrap();
	if (buffer.getString(0, got.length) != "pong")
		return 51;
	return 42;
}
