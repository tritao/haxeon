import haxeon.net.Dns;
import haxeon.net.IpcPipe;
import haxeon.net.IpcServer;
import haxeon.net.NetAddress;
import haxeon.net.TcpConnectOptions;
import haxeon.net.TcpServer;
import haxeon.net.TcpServerOptions;
import haxeon.net.TcpSocket;
import haxeon.net.UdpOptions;
import haxeon.net.UdpSocket;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.async.AsyncRuntime;
import haxeon.platform.core.Runtime;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitConstants;
import nativekit.ffi.NativeKitTypes.FileWatchOptions;
import nativekit.ffi.NativeKitTypes.InitOptions;
import std.async.AsyncLoop;
import std.async.Future;
import std.async.Timers;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.Files;
import std.process.Environment;
import std.process.OperatingSystem;
import std.random.Random;
import std.test.Expect;
import std.time.Clock;
import std.time.Instant;

/** Addresses read and write as text, compare, and refuse a port no socket has. */
@:test function addresses():Void
	withEvents(_ -> {
		var four = some(NetAddress.parse("127.0.0.1", 80)), six = some(NetAddress.parse("0:0::1", 443));
		Expect.equal('$four $six', "127.0.0.1:80 [::1]:443");
		Expect.that(!four.isV6() && six.isV6());
		Expect.equal(six.host(), "::1");
		Expect.that(four.withPort(81).withPort(80).equals(four));
		Expect.that(!four.withPort(81).equals(four) && !four.equals(six.withPort(80)));
		for (text in ["", "localhost", "127.0.0.256", "::1::"])
			Expect.that(NetAddress.parse(text) == null, text);
		for (port in [-1, 65536])
			Expect.that(refuses(() -> _ = NetAddress.parse("::1", port)), '$port');
	});

/** A client and a server exchange bytes both ways, tell each other the end, and hear of it once each. */
@:test function tcpEcho():Void
	withEvents(events -> {
		scoped var server = TcpServer.listen(events).unwrap();
		Expect.that(server.address.port > 0 && server.address.host() == "127.0.0.1");
		var log:Array<String> = [];
		var peer:Null<NetAddress> = null;
		server.onConnection(socket -> {
			peer = socket.remoteAddress;
			socket.onData(bytes -> socket.write(bytes).unwrap());
			socket.onEnd(() -> {
				log.push("server end");
				socket.writeText("!").unwrap();
				socket.shutdown().unwrap();
			});
			socket.onClose(error -> log.push('server closed ${error == null}'));
		});
		var client = connect(events, server);
		Expect.that(some(client.remoteAddress).equals(server.address));
		var received = new BytesBuffer();
		client.onData(received.add);
		client.onEnd(() -> log.push("client end"));
		client.onClose(error -> log.push('client closed ${error == null} ${client.closed}'));
		client.writeText("olá, ").unwrap();
		pump(events, () -> received.length == 6);
		client.writeText("world").unwrap();
		client.shutdown().unwrap();
		pump(events, () -> log.length == 4);
		Expect.equal(received.getBytes().toString(), "olá, world!");
		log.sort((a, b) -> a < b ? -1 : 1);
		Expect.equal(log.join(", "), "client closed true true, client end, server closed true, server end");
		Expect.that(some(peer).equals(some(client.localAddress)));
		Expect.that(isClosed(client.write(Bytes.alloc(1))) && client.pendingBytes() == 0);
	});

/**
 * A reader that pauses stops its writer at a bounded amount, well below what is sent, and everything arrives in order once
 * it goes on.
 */
@:test function tcpBackpressure():Void
	withEvents(events -> {
		final piece = 65536, pieces = 256;
		var options = new TcpServerOptions();
		options.readHighWaterBytes = 131072;
		scoped var server = TcpServer.listen(events, options).unwrap();
		var reader:Null<TcpSocket> = null, received = 0, wrong = 0, closed = false;
		server.onConnection(socket -> {
			reader = socket;
			socket.pause();
			socket.onData(bytes -> {
				for (index in 0...bytes.length)
					if (bytes.get(index) != patternAt(received + index))
						wrong++;
				received += bytes.length;
			});
			socket.onEnd(() -> socket.shutdown().unwrap());
			socket.onClose(_ -> closed = true);
		});
		var limits = new TcpConnectOptions();
		limits.writeHighWaterBytes = 131072;
		var client = connect(events, server, limits);
		var sent = 0, blocked = 0;
		function fill():Void {
			while (sent < pieces) {
				var bytes = Bytes.alloc(piece);
				for (index in 0...piece)
					bytes.set(index, patternAt(sent * piece + index));
				switch client.write(bytes) {
					case Ok(): sent++;
					case Err(Busy):
						blocked++;
						return;
					case Err(error):
						Expect.that(false, error.describe());
						return;
				}
			}
			client.shutdown().unwrap();
		}
		client.onWriteDrain(fill);
		fill();
		// Until the kernel's own buffers are full too, and nothing moves any more.
		var before = -1;
		while (before != sent) {
			before = sent;
			settle(events, 0.3);
		}
		Expect.that(blocked > 0 && sent < pieces, 'blocked $blocked times after $sent pieces');
		Expect.equal(received, 0);
		var paused = some(reader);
		// One read can pass the mark, by no more than its own size.
		Expect.that(paused.bufferedBytes() >= 131072 && paused.bufferedBytes() <= 131072 + 65536,
			'${paused.bufferedBytes()} bytes are buffered');
		Expect.that(client.pendingBytes() > 0);
		paused.resume();
		pump(events, () -> closed);
		Expect.equal(received, piece * pieces);
		Expect.equal(wrong, 0);
		client.dispose();
	});

/**
 * An echo that waits for a client which sends everything before it reads anything (the example of docs/reference/NET.md)
 * returns every byte in order.
 */
@:test function tcpEchoWaitsForItsClient():Void
	withEvents(events -> {
		final piece = 65536, pieces = 128;
		var options = new TcpServerOptions();
		options.readHighWaterBytes = 65536;
		options.writeHighWaterBytes = 65536;
		scoped var server = TcpServer.listen(events, options).unwrap();
		var refused = 0;
		server.onConnection(socket -> {
			var held:Null<Bytes> = null;
			function send(bytes:Bytes):Void {
				if (socket.write(bytes).match(Err(Busy))) {
					refused++;
					held = bytes;
					socket.pause();
				}
			}
			socket.onWriteDrain(() -> {
				var waiting = held;
				held = null;
				if (waiting != null)
					send(waiting);
				if (held == null)
					socket.resume();
			});
			socket.onData(send);
			socket.onEnd(() -> _ = socket.shutdown());
		});
		var limits = new TcpConnectOptions();
		limits.writeHighWaterBytes = piece * pieces;
		limits.readHighWaterBytes = 65536;
		var client = connect(events, server, limits);
		var received = 0, wrong = 0, closed = false;
		client.pause();
		client.onData(bytes -> {
			for (index in 0...bytes.length)
				if (bytes.get(index) != patternAt(received + index))
					wrong++;
			received += bytes.length;
		});
		client.onClose(error -> closed = error == null);
		for (part in 0...pieces) {
			var bytes = Bytes.alloc(piece);
			for (index in 0...piece)
				bytes.set(index, patternAt(part * piece + index));
			client.write(bytes).unwrap();
		}
		client.shutdown().unwrap();
		pump(events, () -> refused > 0);
		client.resume();
		pump(events, () -> closed);
		Expect.equal(received, piece * pieces);
		Expect.equal(wrong, 0);
	});

/** `onReadable` and `read` take bytes at the program's own pace, up to the end. */
@:test function tcpPull():Void
	withEvents(events -> {
		scoped var server = TcpServer.listen(events).unwrap();
		server.onConnection(socket -> {
			socket.writeText("abcdefghij").unwrap();
			socket.shutdown().unwrap();
		});
		var client = connect(events, server);
		var parts:Array<String> = [], ended = false;
		client.onReadable(() -> {
			while (true) {
				var bytes = client.read(4).unwrap();
				if (bytes == null)
					return;
				if (bytes.length == 0) {
					ended = true;
					return;
				}
				parts.push(bytes.toString());
			}
		});
		pump(events, () -> ended);
		Expect.equal(parts.join(""), "abcdefghij");
		Expect.that(parts.all(part -> part.length <= 4));
		client.dispose();
	});

/** Many connections at once each get their own answer. */
@:test function tcpManyConnections():Void
	withEvents(events -> {
		final count = 200;
		scoped var server = TcpServer.listen(events).unwrap();
		server.onConnection(socket -> {
			socket.onData(bytes -> socket.write(bytes).unwrap());
			socket.onEnd(() -> socket.shutdown().unwrap());
		});
		var right = 0, closed = 0;
		for (index in 0...count) {
			TcpSocket.connect(events, "127.0.0.1", server.address.port).onComplete(outcome -> {
				var socket = connectedOf(outcome);
				var text = "";
				socket.onData(bytes -> text += bytes.toString());
				socket.onClose(error -> {
					closed++;
					if (error == null && text == 'client $index')
						right++;
				});
				socket.writeText('client $index').unwrap();
				socket.shutdown().unwrap();
			});
		}
		pump(events, () -> closed == count);
		Expect.equal(right, count);
	});

/** What the network refuses is an `Err`, what the program gets wrong throws, and a disposed socket is a closed one. */
@:test function tcpFailures():Void
	withEvents(events -> {
		var server = TcpServer.listen(events).unwrap();
		var port = server.address.port;
		Expect.that(switch TcpServer.listen(events, new TcpServerOptions(null, port)) {
			case Err(Network(AddressInUse)): true;
			case _: false;
		}, "a port in use");
		server.dispose();
		server.dispose();
		Expect.that(server.isDisposed());
		Expect.that(switch settled(events, TcpSocket.connect(events, "127.0.0.1", port)) {
			case Err(Network(ConnectionFailed(_))): true;
			case _: false;
		}, "nobody listens");
		Expect.that(switch settled(events, TcpSocket.connect(events, "no-such-host.invalid", 80)) {
			case Err(Network(HostNotFound)): true;
			case _: false;
		}, "an unknown name");
		Expect.that(refuses(() -> _ = TcpSocket.connect(events, "127.0.0.1", 65536)), "a port outside the range");

		scoped var other = TcpServer.listen(events).unwrap();
		var cancelled = TcpSocket.connect(events, "127.0.0.1", other.address.port);
		Expect.that(cancelled.cancel());
		Expect.that(some(cancelled.outcome).match(Cancelled));

		var client = connect(events, other);
		var told = false;
		client.onClose(_ -> told = true);
		client.dispose();
		client.dispose();
		Expect.that(client.closed && isClosed(client.writeText("late")) && isClosed(client.shutdown()));
		Expect.that(client.read().isErr() && client.setNoDelay(true).isErr());
		settle(events, 0.1);
		Expect.that(!told, "dispose told onClose");
	});

/** A peer that resets the connection ends it with an error, after what it had sent. */
@:test function tcpReset():Void
	withEvents(events -> {
		scoped var server = TcpServer.listen(events).unwrap();
		var broken:Null<NativeKitError> = null, closed = false;
		server.onConnection(socket -> {
			socket.onData(_ -> {});
			socket.onClose(error -> {
				broken = error;
				closed = true;
			});
			// More than the client takes, so that its closing resets the connection.
			socket.write(Bytes.alloc(4194304)).unwrap();
		});
		var limits = new TcpConnectOptions();
		limits.readHighWaterBytes = 1;
		var client = connect(events, server, limits);
		pump(events, () -> client.bufferedBytes() > 0);
		client.dispose();
		pump(events, () -> closed);
		Expect.that(some(broken).match(Network(_)), "no error came");
	});

/** A handler that throws reaches whoever polls, and neither the connections nor the bytes after it are lost. */
@:test function throwingHandlers():Void
	withEvents(events -> {
		scoped var server = TcpServer.listen(events).unwrap();
		var clients = [for (_ in 0...3) connect(events, server)];
		settle(events, 0.1);
		var accepted = 0, text = "", thrown = 0;
		try server.onConnection(socket -> {
			accepted++;
			socket.onData(bytes -> {
				text += bytes.toString();
				throw new Exception("data");
			});
			if (accepted == 1)
				throw new Exception("connection");
		}) catch (error:Exception) {
			Expect.equal(error.message, "connection");
			thrown++;
		}
		pump(events, () -> accepted == 3);
		for (part in ["a", "b"]) {
			clients[0].writeText(part).unwrap();
			var before = thrown;
			while (thrown == before) {
				try pump(events, () -> false) catch (error:Exception) {
					Expect.equal(error.message, "data");
					thrown++;
				}
			}
		}
		Expect.equal(text, "ab");
	});

/** Datagrams keep their bounds and their sender, an empty one too, and one no network carries is refused. */
@:test function udpExchange():Void
	withEvents(events -> {
		var server = UdpSocket.open(events).unwrap();
		var client = UdpSocket.open(events, new UdpOptions("127.0.0.1")).unwrap();
		server.onMessage((bytes, from) -> {
			Expect.that(from.equals(client.address), '$from');
			server.sendText('${bytes.length}', from).unwrap();
		});
		var answers:Array<String> = [];
		client.onMessage((bytes, _) -> answers.push(bytes.toString()));
		for (size in [5, 0, 60000]) {
			var known = answers.length;
			client.send(Bytes.alloc(size), server.address).unwrap();
			pump(events, () -> answers.length > known);
		}
		Expect.equal(answers.join(" "), "5 0 60000");
		Expect.that(client.send(Bytes.alloc(70000), server.address).match(Err(TooLarge)));
		client.setBroadcast(true).unwrap();
		client.setMulticast(2, false).unwrap();

		client.pause();
		server.sendText("waits", client.address).unwrap();
		settle(events, 0.1);
		Expect.equal(answers.length, 3);
		client.resume();
		pump(events, () -> answers.length == 4);
		Expect.equal(client.sendFailures(), 0);
		client.dispose();
		Expect.that(client.isDisposed() && isClosed(client.send(Bytes.alloc(1), server.address)));
	});

/** A pipe carries bytes both ways between its ends, takes its file away, and says what stands in its way. */
@:test function ipcEcho():Void
	withEvents(events -> {
		var path = pipePath("echo");
		scoped var server = IpcServer.listen(events, path).unwrap();
		Expect.equal(server.path, path);
		Expect.that(IpcServer.listen(events, path).match(Err(Network(AddressInUse))));
		server.onConnection(pipe -> {
			pipe.onData(bytes -> pipe.write(bytes).unwrap());
			pipe.onEnd(pipe.dispose);
		});
		var pipe = settled(events, IpcPipe.connect(events, path)).unwrap();
		var text = "", closed = false;
		pipe.onData(bytes -> text += bytes.toString());
		pipe.onClose(_ -> closed = true);
		pipe.writeText("over a pipe").unwrap();
		pump(events, () -> text.length == 11);
		Expect.equal(text, "over a pipe");
		pipe.shutdown().unwrap();
		pump(events, () -> closed);
		server.dispose();
		Expect.that(!Files.metadata(path).isOk(), "the socket file is still there");
		Expect.that(switch settled(events, IpcPipe.connect(events, path)) {
			case Err(NotFound), Err(Network(ConnectionFailed(_))): true;
			case _: false;
		}, "nobody listens");
	});

/** Names resolve to addresses with the port asked for, an address to itself, and an unknown name to an error. */
@:test function dnsResolve():Void
	withEvents(events -> {
		var local = settled(events, Dns.resolve(events, "localhost", 8080, IPv4)).unwrap();
		Expect.that(local.length > 0 && local.all(address -> !address.isV6() && address.port == 8080));
		Expect.that(local.any(address -> address.host() == "127.0.0.1"));
		var itself = settled(events, Dns.resolve(events, "::1")).unwrap();
		Expect.equal([for (address in itself) address.toString()].join(" "), "[::1]:0");
		Expect.that(settled(events, Dns.resolve(events, "no-such-host.invalid")).match(Err(Network(HostNotFound))));
		// Several at once, each with its own answer.
		var many = [for (index in 1...20) Dns.resolve(events, '127.0.0.$index', index)];
		pump(events, () -> many.all(lookup -> lookup.isComplete()));
		for (index => lookup in many)
			Expect.equal(settled(events, lookup).unwrap()[0].toString(), '127.0.0.${index + 1}:${index + 1}');
	});

/** A cancelled lookup settles as cancelled, and so do the lookups and connections the runtime leaves behind. */
@:test function shutdownEndsWhatIsLeft():Void {
	var left:Array<Future<Result<Array<NetAddress>, NativeKitError>>> = [];
	var server:Null<TcpServer> = null, socket:Null<TcpSocket> = null, udp:Null<UdpSocket> = null;
	withEvents(events -> {
		var cancelled = Dns.resolve(events, "localhost");
		_ = cancelled.cancel();
		pump(events, cancelled.isComplete);
		Expect.that(some(cancelled.outcome).match(Cancelled) || some(cancelled.outcome).match(Success(_)));
		var listening = TcpServer.listen(events).unwrap();
		server = listening;
		socket = connect(events, listening);
		udp = UdpSocket.open(events).unwrap();
		left.push(Dns.resolve(events, "localhost"));
	});
	Expect.that(some(left[0].outcome).match(Cancelled));
	Expect.that(some(server).isDisposed() && some(socket).closed && some(udp).isDisposed());
	Expect.that(isClosed(some(socket).writeText("late")));
}

/**
 * NativeKit without windows, which this project is built with as it uses only "io" of it, brings no library of a desktop into
 * the process. A program compiled ahead of time holds it, and loads no NativeKit either.
 */
@:test function loadsNoGuiLibrary():Void
	withEvents(_ -> {
		if (Environment.operatingSystem() != OperatingSystem.Linux)
			return;
		var maps = Files.readText("/proc/self/maps").unwrap();
		#if hlc
		Expect.that(!maps.contains("libnativekit"), "NativeKit is loaded beside the program");
		#else
		Expect.that(maps.contains("libnativekit"), "NativeKit is not loaded");
		#end
		for (name in ["libgtk", "libgdk", "libwebkit", "libX11", "libwayland", "libEGL", "libGL", "libuv"])
			Expect.that(!maps.contains(name), '$name is loaded');
	});

/** What the headless variant lacks, such as a file watcher, throws where the program calls it and leaves the rest working. */
@:test function missingFunctionsThrow():Void
	withEvents(events -> {
		var threw = false;
		try _ = NativeKit.nk_file_watch_create(new FileWatchOptions()) catch (_:Exception) {
			threw = true;
		}
		Expect.that(threw, "the headless library watches files");
		Expect.that(settled(events, Dns.resolve(events, "127.0.0.1")).isOk());
	});

/** Names, a server and its client, written with `await` and run without a polling loop. */
@:test function asyncEcho():Void
	withEvents(events -> {
		var text = AsyncRuntime.run(events, async () -> {
			var hosts = (await Dns.resolveAsync("localhost", IPv4)).unwrap();
			Expect.that(hosts.contains("127.0.0.1"), hosts.join(" "));
			Expect.that((await Dns.resolveAsync("no-such-host.invalid")).match(Err(Network(HostNotFound))));

			scoped var server = TcpServer.listen(events).unwrap();
			var serving = echoClients(server, 2);
			var texts = await Future.all([
				converse(server.address, ["olá, ", "world"]),
				converse(server.address, ["second"])
			]);
			Expect.equal(await serving, 2);
			return texts.join(" ");
		});
		Expect.equal(text, "olá, world second");
	});

/** Awaiting writes slows a sender down to its reader, and everything arrives in order, with timers going on beside. */
@:test function asyncBackpressure():Void
	withEvents(events -> {
		final piece = 65536, pieces = 64;
		var options = new TcpServerOptions();
		options.readHighWaterBytes = 65536;
		var server = TcpServer.listen(events, options).unwrap(), port = server.address.port, sent = 0;
		defer server.dispose();
		var limits = new TcpConnectOptions();
		limits.writeHighWaterBytes = 65536;
		async function send():Future<Void> {
			scoped var client = (await TcpSocket.connectAsync("127.0.0.1", port, limits)).unwrap();
			for (part in 0...pieces) {
				var bytes = Bytes.alloc(piece);
				for (index in 0...piece)
					bytes.set(index, patternAt(part * piece + index));
				(await client.writeAllAsync(bytes)).unwrap();
				sent++;
			}
			client.shutdown().unwrap();
			Expect.equal((await client.readAsync()).unwrap().length, 0);
		}
		AsyncRuntime.run(events, async () -> {
			var sending = send();
			scoped var reader = (await server.acceptAsync()).unwrap();
			var received = 0, wrong = 0;
			while (true) {
				var bytes = (await reader.readAsync(50000)).unwrap();
				if (bytes.length == 0)
					break;
				Expect.that(bytes.length <= 50000);
				for (index in 0...bytes.length)
					if (bytes.get(index) != patternAt(received + index))
						wrong++;
				received += bytes.length;
				if (received < piece * 4)
					await Timers.delay(1);
			}
			reader.shutdown().unwrap();
			await sending;
			Expect.equal(received, piece * pieces);
			Expect.equal(wrong, 0);
			Expect.equal(sent, pieces);
		});
	});

/** What waits for a socket ends with it, is cancelled without losing bytes, and is refused beside a handler. */
@:test function asyncEndings():Void
	withEvents(events -> AsyncRuntime.run(events, async () -> {
		var server = TcpServer.listen(events).unwrap();
		var port = server.address.port;
		var accepting = server.acceptAsync();
		Expect.that(refuses(() -> _ = server.acceptAsync()), "two accepts at once");
		Expect.that(accepting.cancel() && some(accepting.outcome).match(Cancelled));

		var limits = new TcpConnectOptions();
		limits.writeHighWaterBytes = 1;
		var client = (await TcpSocket.connectAsync("127.0.0.1", port, limits)).unwrap();
		var peer = (await server.acceptAsync()).unwrap();
		var reading = peer.readAsync();
		Expect.that(refuses(() -> _ = peer.readAsync()), "two reads at once");
		Expect.that(reading.cancel() && some(reading.outcome).match(Cancelled));
		(await client.writeAllAsync(Bytes.ofString("kept"))).unwrap();
		Expect.equal((await peer.readAsync(2)).unwrap().toString(), "ke");
		Expect.equal((await peer.readAsync(9)).unwrap().toString(), "pt");

		// More than the system's buffers hold, so that the ones after it wait.
		(await client.writeAllAsync(Bytes.alloc(33554432))).unwrap();
		var waits = [for (_ in 0...2) client.writeAllAsync(Bytes.alloc(1))];
		Expect.that(waits.all(write -> !write.isComplete()));
		Expect.that(waits[0].cancel() && !waits[1].isComplete());
		var last = client.readAsync();
		client.dispose();
		Expect.that(isClosed(await waits[1]));
		Expect.that((await last).match(Err(Network(Closed))) && (await client.readAsync()).match(Err(Network(Closed))));
		peer.dispose();

		accepting = server.acceptAsync();
		server.dispose();
		Expect.that((await accepting).match(Err(Network(Closed))));
		Expect.that((await TcpSocket.connectAsync("127.0.0.1", port)).match(Err(Network(ConnectionFailed(_)))));
	}));

/** The runtime's pump is the thread's loop: timers settle in `poll`, a failure reaches the caller, and it ends with it. */
@:test function asyncLoopIsThePump():Void {
	withEvents(events -> {
		Expect.that(EventPump.current() == events);
		var timer = Timers.delay(1);
		Clock.sleep(0.05);
		Expect.that(!timer.isComplete(), "the timer settled outside poll");
		pump(events, timer.isComplete);
		var start = Instant.now();
		var broken = Expect.throws(() -> AsyncRuntime.run(events, async () -> {
			await Timers.delay(1);
			throw new Exception("broken");
		}));
		Expect.equal(broken?.message ?? "", "broken");
		// What was posted beside an action that throws still runs.
		var ran = 0;
		events.post(() -> throw new Exception("posted"));
		events.post(() -> ran++);
		_ = Expect.throws(() -> _ = events.poll());
		pump(events, () -> ran == 1);
		Expect.that(start.elapsed() < 0.9, "a wake was missed");
	});
	Expect.that(EventPump.current() == null && AsyncLoop.current() == null);
	Expect.that(refuses(() -> _ = TcpSocket.connectAsync("127.0.0.1", 1)), "there is no pump");
}

/** Accepts `count` clients, and sends back what each sends until its end. */
async function echoClients(server:TcpServer, count:Int):Future<Int> {
	var clients:Array<Future<Bool>> = [];
	for (_ in 0...count)
		clients.push(echo((await server.acceptAsync()).unwrap()));
	return (await Future.all(clients)).length;
}

async function echo(peer:TcpSocket):Future<Bool> {
	scoped var socket = peer;
	while (true) {
		var bytes = (await socket.readAsync()).unwrap();
		if (bytes.length == 0)
			return socket.shutdown().isOk();
		(await socket.writeAllAsync(bytes)).unwrap();
	}
}

/** Sends each of `parts` once the one before came back; answers all that came. */
async function converse(address:NetAddress, parts:Array<String>):Future<String> {
	scoped var socket = (await TcpSocket.connectAsync(address.host(), address.port)).unwrap();
	var received = new BytesBuffer(), sent = 0;
	for (part in parts) {
		var bytes = Bytes.ofString(part);
		sent += bytes.length;
		(await socket.writeAllAsync(bytes)).unwrap();
		while (received.length < sent)
			received.add((await socket.readAsync()).unwrap());
	}
	socket.shutdown().unwrap();
	Expect.equal((await socket.readAsync()).unwrap().length, 0);
	return received.getBytes().toString();
}

function withEvents(run:(EventPump) -> Void):Void {
	scoped var runtime = Runtime.startNative(new InitOptions {
		api_version = NativeKitConstants.NK_API_VERSION,
		event_queue_capacity = 1024
	});
	run(runtime.events);
}

/** Polls until `done`, for ten seconds at most. */
function pump(events:EventPump, done:() -> Bool):Void {
	var start = Instant.now();
	while (!done()) {
		if (!events.poll())
			events.wait(0.05);
		if (start.elapsed() > 10)
			throw new Exception("nothing more happened");
	}
}

/** Polls for `seconds`, whatever happens. */
function settle(events:EventPump, seconds:Float):Void {
	var start = Instant.now();
	while (start.elapsed() < seconds)
		if (!events.poll())
			events.wait(0.02);
}

function settled<T>(events:EventPump, future:Future<Result<T, NativeKitError>>):Result<T, NativeKitError> {
	pump(events, future.isComplete);
	return switch future.outcome {
		case Success(result): result;
		case _: Err(Cancelled);
	};
}

function connect(events:EventPump, server:TcpServer, ?options:TcpConnectOptions):TcpSocket
	return settled(events, TcpSocket.connect(events, "localhost", server.address.port, options)).unwrap();

function connectedOf(outcome:std.async.Outcome<Result<TcpSocket, NativeKitError>>):TcpSocket
	return switch outcome {
		case Success(result): result.unwrap();
		case _: throw new Exception("the connection was cancelled");
	};

function isClosed(result:Result<Void, NativeKitError>):Bool
	return result.match(Err(Network(Closed)));

function some<T>(value:Null<T>):T
	return value ?? throw new Exception("nothing is there");

function patternAt(index:Int):Int
	return (index * 31 + (index >> 12)) & 255;

function refuses(call:() -> Void):Bool {
	try call() catch (_:BindingError) {
		return true;
	}
	return false;
}

function pipePath(name:String):String {
	var file = 'haxeon-net-$name-${Random.fromEntropy().int(1000000)}';
	return Environment.operatingSystem() == OperatingSystem.Windows ? '\\\\.\\pipe\\$file'
		: Environment.temporaryDirectory().join('$file.sock').toString();
}
