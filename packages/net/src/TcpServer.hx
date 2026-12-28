package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.OwnedTcpListenerHandle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;

/** Listens for TCP connections, and gives each to `onConnection` in `EventPump.poll`. */
class TcpServer implements Disposable {
	/** The address the server listens on, with the port the system chose for port 0. */
	public final address:NetAddress;

	final key:Int;
	final registration:DisposalRegistration;
	var connectionHandler:Null<(TcpSocket) -> Void> = null;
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

	/** Stops listening and releases the port. Connections already given out go on. Repeated calls are safe. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		connectionHandler = null;
		IoRouter.detach(key);
		registration.detach();
		_ = owned.close();
	}

	/** Whether the server was disposed. */
	public function isDisposed():Bool
		return disposed;

	function acceptWaiting():Void {
		while (true) {
			final handler = connectionHandler;
			if (handler == null)
				return;
			var accepted = NativeKitIo.nk_tcp_listener_accept(owned.borrow());
			if (accepted.status != NativeResult.Ok)
				return;
			var socket = TcpSocket(events, accepted.out_tcp);
			socket.connected();
			try handler(socket) catch (error:Exception) {
				// NativeKit announces nothing before the rest was accepted.
				events.post(acceptWaiting);
				throw error;
			}
		}
	}
}
