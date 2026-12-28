package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.NativeIoStreamInfo;
import nativekit.ffi.NativeKitIoTypes.OwnedPipeHandle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.bytes.Bytes;

/**
 * A connection to another process of this machine, made with `connect` or by an `IpcServer`: a Unix domain socket, or a
 * named pipe on Windows. A named pipe has no `shutdown` of one side: there the peer sees the end when this one closes.
 */
class IpcPipe extends StreamSocket {
	internal function new(events:EventPump, final owned:OwnedPipeHandle)
		super(events, owned.rawValue);

	/**
	 * Connects to the `IpcServer` at `path`. The future settles as this thread's event pump (`EventPump.current`) polls, with
	 * `NotFound` or a failed connection where nobody listens; without a pump this throws. Cancelling it gives up.
	 */
	public static function connect(path:String,
			?options:IpcConnectOptions):Future<Result<IpcPipe, NativeKitError>> {
		var events = IoRouter.currentPump("IpcPipe.connect");
		var created = NativeKitIo.nk_pipe_connect((options ?? IpcConnectOptions()).nativeValue(path));
		return switch NativeKitStatus.made(created.status, "IpcPipe.connect", NativeKit.nk_last_error(),
			() -> IpcPipe(events, created.out_pipe)) {
				case Ok(pipe): StreamSocket.connecting(pipe);
				case Err(error): Future.resolved(Err(error));
			};
	}

	internal override function readInto(buffer:Bytes):Result<Null<Int>, NativeKitError> {
		var read = NativeKitIo.nk_pipe_read(owned.borrow(), buffer, buffer.length);
		return StreamSocket.readResult(read.status, read.out_read);
	}

	internal override function writeNative(bytes:Bytes):NativeResult
		return NativeKitIo.nk_pipe_write(owned.borrow(), bytes);

	internal override function shutdownNative():NativeResult
		return NativeKitIo.nk_pipe_shutdown(owned.borrow());

	internal override function infoNative():Null<NativeIoStreamInfo> {
		var info = NativeKitIo.nk_pipe_info_get(owned.borrow());
		return info.status == NativeResult.Ok ? info.out_info : null;
	}

	internal override function closeNative():Void
		_ = owned.close();
}
