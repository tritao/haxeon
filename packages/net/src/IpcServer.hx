package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.OwnedPipeListenerHandle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;

/**
 * Listens for connections from other processes of this machine, on a Unix domain socket or, on Windows, a named pipe, and
 * gives each to `onConnection` in `EventPump.poll`.
 */
class IpcServer implements Disposable {
	/** Where the server listens, for `IpcPipe.connect`. */
	public final path:String;

	final key:Int;
	final registration:DisposalRegistration;
	var connectionHandler:Null<(IpcPipe) -> Void> = null;
	var disposed = false;

	function new(final events:EventPump, final owned:OwnedPipeListenerHandle, path:String) {
		this.path = path;
		key = owned.rawValue;
		registration = events.registerShutdown(dispose);
		IoRouter.attach(events, key, (_, _) -> acceptWaiting);
	}

	/**
	 * Starts to listen at `path`: a file to make, of at most about 100 bytes, or `\\.\pipe\NAME` on Windows. A file that is
	 * there fails with `Err(Network(AddressInUse))`, also one a killed process left, which the program has to remove.
	 */
	public static function listen(events:EventPump, path:String,
			?options:IpcServerOptions):Result<IpcServer, NativeKitError> {
		IoRouter.requirePump(events, "IpcServer.listen");
		var created = NativeKitIo.nk_pipe_listen((options ?? IpcServerOptions()).nativeValue(path));
		return NativeKitStatus.made(created.status, "IpcServer.listen", NativeKit.nk_last_error(),
			() -> IpcServer(events, created.out_listener, path));
	}

	/**
	 * Gives each connection to `handler`, starting with those that wait. Set the connection's own handlers before `handler`
	 * returns. Connections wait while there is no handler.
	 */
	public function onConnection(escaping handler:(IpcPipe) -> Void):Void {
		connectionHandler = handler;
		acceptWaiting();
	}

	/** Stops listening and removes the socket file. Connections already given out go on. Repeated calls are safe. */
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
			var accepted = NativeKitIo.nk_pipe_listener_accept(owned.borrow());
			if (accepted.status != NativeResult.Ok)
				return;
			try handler(IpcPipe(events, accepted.out_pipe)) catch (error:Exception) {
				// NativeKit announces nothing before the rest was accepted.
				events.post(acceptWaiting);
				throw error;
			}
		}
	}
}
