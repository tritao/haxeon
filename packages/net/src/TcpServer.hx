package haxeon.net;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.OwnedTcpListenerHandle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.async.Promise;

/** Listens for TCP connections, and gives each to `onConnection` in `EventPump.poll`, or to `acceptAsync`. */
class TcpServer implements Disposable {
	/** The address the server listens on, with the port the system chose for port 0. */
	public final address:NetAddress;

	final key:Int;
	final registration:DisposalRegistration;
	var connectionHandler:Null<(TcpSocket) -> Void> = null;
	/** The `acceptAsync` that waits for a connection. */
	var pendingAccept:Null<Promise<Result<TcpSocket, NativeKitError>>> = null;
	var disposed = false;

	function new(final events:EventPump, final owned:OwnedTcpListenerHandle, address:NetAddress) {
		this.address = address;
		key = owned.rawValue;
		registration = events.registerShutdown(dispose);
		IoRouter.attach(events, key, (_, _) -> acceptWaiting);
	}

	/** Starts to listen: on a free port of `127.0.0.1`, unless `options` say otherwise. */
	public static function listen(events:EventPump, ?options:TcpServerOptions):Result<TcpServer, NativeKitError> {
		IoRouter.requirePump(events, "TcpServer.listen");
		var created = NativeKitIo.nk_tcp_listen((options ?? TcpServerOptions()).nativeValue());
		return NativeKitStatus.made(created.status, "TcpServer.listen", NativeKit.nk_last_error(), () -> {
			var bound = NativeKitIo.nk_tcp_listener_address(created.out_listener.borrow());
			NativeKitStatus.check(bound.status, "TcpServer.listen", NativeKit.nk_last_error());
			TcpServer(events, created.out_listener, NetAddress(bound.out_address));
		});
	}

	/**
	 * Gives each connection to `handler`, starting with those that wait. Set the connection's own handlers before `handler`
	 * returns. Connections wait while there is no handler.
	 */
	public function onConnection(escaping handler:(TcpSocket) -> Void):Void {
		connectionHandler = handler;
		acceptWaiting();
	}

	/**
	 * The next connection, for `await`, in place of `onConnection`: `Err(Network(Closed))` once the server is disposed. One
	 * call at a time, on the thread that polls. Cancelling it takes no connection.
	 */
	public function acceptAsync():Future<Result<TcpSocket, NativeKitError>> {
		if (connectionHandler != null || pendingAccept != null) {
			throw BindingError.invalidState("TcpServer.acceptAsync",
				"Connections go to onConnection or to one acceptAsync at a time");
		}
		var waiting = accept();
		if (waiting != null)
			return Future.resolved(waiting);
		var promise = Promise<Result<TcpSocket, NativeKitError>>();
		var forget = () -> {
			if (pendingAccept == promise)
				pendingAccept = null;
		};
		promise.setControls(() -> {
			forget();
			promise.cancel();
		}, forget);
		pendingAccept = promise;
		return promise.future;
	}

	/** Stops listening and releases the port. Connections already given out go on. Repeated calls are safe. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		connectionHandler = null;
		IoRouter.detach(key);
		registration.detach();
		_ = owned.close();
		settleAccept();
	}

	/** Whether the server was disposed. */
	public function isDisposed():Bool
		return disposed;

	/** The next connection that waits, or null for none. */
	function accept():Null<Result<TcpSocket, NativeKitError>> {
		var accepted = NativeKitIo.nk_tcp_listener_accept(owned.borrow());
		return switch accepted.status {
			case NativeResult.Ok:
				var socket = TcpSocket(events, accepted.out_tcp);
				socket.connected();
				Ok(socket);
			case NativeResult.IoWouldBlock: null;
			case NativeResult.ErrorInvalidHandle: Err(Network(Closed));
			case status: Err(NativeKitStatus.reported(status, NativeKit.nk_last_error()));
		};
	}

	/** Gives the `acceptAsync` in progress what there is for it. */
	function settleAccept():Void {
		var waiting = pendingAccept;
		if (waiting == null)
			return;
		var accepted = accept();
		if (accepted == null)
			return;
		pendingAccept = null;
		waiting.complete(accepted);
	}

	function acceptWaiting():Void {
		settleAccept();
		while (true) {
			final handler = connectionHandler;
			if (handler == null)
				return;
			var socket = switch accept() {
				case Ok(connection): connection;
				case _: return;
			};
			try handler(socket) catch (error:Exception) {
				// NativeKit announces nothing before the rest was accepted.
				events.post(acceptWaiting);
				throw error;
			}
		}
	}
}
