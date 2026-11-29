# Networking

`std.net` opens TCP connections, listens for them, and sends and receives UDP datagrams, over IPv4 and IPv6, on
HashLink and the C backend ([ADR 0007](../adr/0007-standard-library-layout.md) section 11). It is not available on Wasm,
which has no sockets until its host offers them.

```haxe
import std.net.TcpStream;

/** The first line a server sends when one connects. */
function banner(host:String, port:Int):Result<String, String> {
	scoped var stream = switch TcpStream.connectTo(host, port, 5) {
		case Ok(connected): connected;
		case Err(error): return Err('cannot connect: ${error.describe()}');
	};
	return switch new std.io.BufferedReader(stream).readLine() {
		case Ok(line): Ok(line ?? "");
		case Err(error): Err('cannot read: ${error.describe()}');
	};
}
```

## Errors

Opening fails with a `NetError`, where the cases matter: `NotFound` (a name with no address), `ConnectionRefused`,
`Unreachable`, `AddressInUse`, `AddressNotAvailable`, `PermissionDenied`, `TimedOut`, `Unsupported`, and
`Io(code, message)`. Once open, a socket fails as every stream does, with a `std.io.IoError` ([Streams](IO.md)):
`Closed` when the peer reset the connection, `TimedOut` past a timeout.

## Addresses

- `IpAddress.parse(text)` reads dotted IPv4 (`"127.0.0.1"`) or IPv6 (`"::1"`), or answers null; `toString` writes
  RFC 5952's shortest form. `IpAddress.loopback(v6)` and `IpAddress.any(v6)` are the loopback and every-interface
  addresses. `isV6`, `isLoopback` and `equals` answer for an address.
- `new SocketAddress(ip, port)` is an address and a port, written `127.0.0.1:80` or `[::1]:80`.
- `Dns.resolve(name)` answers every address a name has, in the order the system prefers; an address written as text is
  itself. `Dns.reverse(ip)` answers the name an address resolves back to, and `Dns.hostName()` the machine's own.

## TCP

- `TcpStream.connect(address, timeoutSeconds)` connects to an address; `TcpStream.connectTo(name, port, timeoutSeconds)`
  tries each address the name resolves to in turn. A timeout of -1 waits as long as the system does.
- A `TcpStream` is a `Reader` and a `Writer`: `read`, `readAll`, `readText`, `write`, `writeText`. A read answers 0 once
  the peer has shut its side down. `setReadTimeout(seconds)` and `setWriteTimeout(seconds)` make a read or a write that
  waits longer fail with `TimedOut` (0 waits as long as it takes). `shutdown(Read | Write | Both)` ends a direction;
  `localAddress()` and `peerAddress()` answer the two ends.
- `TcpListener.bind(address, backlog)` listens; `accept()` answers the next connection, waiting for one. Binding port 0
  picks a free port, which `localAddress()` reports.

## UDP

- `UdpSocket.bind(address)` opens a socket; `sendTo(buffer, to)` sends one datagram, and `receiveFrom(buffer)` answers
  the next one's length and sender. A datagram longer than the buffer is cut to it; datagrams arrive whole or not at all,
  in any order.
- `connect(peer)` fixes the socket's peer: `send(buffer)` goes to it, and `receive(buffer)` takes only its datagrams.

Every socket closes with `close()`, a `scoped` binding or the collector; using a closed one throws.

Haxe's `sys.net.Socket` and `sys.net.Host` are adapters over `std.net`, with Haxe's behaviour: an IPv4 TCP socket, and
the first IPv4 address of a name (stdlib/UPSTREAM.md).
