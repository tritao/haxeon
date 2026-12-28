# Haxeon net package

`haxeon-net` has sockets that do not block: TCP, UDP, Unix domain sockets (named pipes on Windows) and host names, on
NativeKit. NativeKit moves the bytes on a thread of its own and tells the program through its event pump, so one thread serves
any number of connections. The blocking sockets of the standard library are `std.net`; [NET.md](../../docs/reference/NET.md)
describes both.

```haxe
import haxeon.net.TcpServer;
import haxeon.net.TcpSocket;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;

function main():Void {
	final runtime = Runtime.startHeadless();
	defer runtime.dispose();
	AsyncRuntime.run(runtime.events, async () -> {
		scoped var server = TcpServer.listen(runtime.events).unwrap();
		final accepting = server.accept();
		scoped var client = (await TcpSocket.connect("127.0.0.1", server.address.port)).unwrap();
		scoped var peer = (await accepting).unwrap();
		(await client.writeAll(std.bytes.Bytes.ofString("ping"))).unwrap();
		println((await peer.read()).unwrap().toString());
	});
}
```

- `TcpServer.listen` and `IpcServer.listen` listen; connections come from `accept` (TCP) or go to `onConnection`.
- `TcpSocket.connect` and `IpcPipe.connect` answer a `Future` of a connection. Both are a `StreamSocket`: `read` and `writeAll`
  answer futures, while `onData`, `onEnd`, `onClose`, `onWriteDrain` and `write` serve programs that do not `await`.
- `UdpSocket.open`, `send` and `onMessage` exchange datagrams; `joinGroup` and `setBroadcast` reach many at once.
- `Dns.resolve` answers a `Future` of a name's addresses, and `NetAddress.parse` reads one written as text.

What a program does not read stays with NativeKit up to `readHighWaterBytes`; then its peer has to wait. `write` takes all bytes
or none, and answers `Err(Busy)` when `writeHighWaterBytes` wait already. Failures are `NativeKitError`s, and everything open
closes with the runtime.

`bindings/` holds the interface of `nativekit_io.h`; `tools/update-haxeon-io-hxi.sh` regenerates it, and checks it with
`--check`.

## Tests

```sh
scripts/haxeon test --project packages/net
```
