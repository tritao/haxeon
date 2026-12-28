package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIo;
import nativekit.ffi.NativeKitIoTypes.NativeIoStreamInfo;
import nativekit.ffi.NativeKitIoTypes.OwnedTcpHandle;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.bytes.Bytes;

/** A TCP connection, made with `connect` or by a `TcpServer`. */
class TcpSocket extends StreamSocket {
	/** This end of the connection. */
	public private(set) var localAddress:Null<NetAddress> = null;

	/** The peer's end of the connection. */
	public private(set) var remoteAddress:Null<NetAddress> = null;

	internal function new(events:EventPump, final owned:OwnedTcpHandle)
		super(events, owned.rawValue);

	/**
	 * Connects to `host`, a name or an address, whose addresses are tried in turn. The future settles in `EventPump.poll`;
	 * cancelling it gives up. A `port` outside 0 to 65535 throws.
	 */
	public static function connect(events:EventPump, host:String, port:Int,
			?options:TcpConnectOptions):Future<Result<TcpSocket, NativeKitError>> {
		IoRouter.requirePump(events, "TcpSocket.connect");
		var created = NativeKitIo.nk_tcp_connect((options ?? TcpConnectOptions()).nativeValue(host, port));
		return switch NativeKitStatus.made(created.status, "TcpSocket.connect", NativeKit.nk_last_error(),
			() -> TcpSocket(events, created.out_tcp)) {
				case Ok(socket): StreamSocket.connecting(socket);
				case Err(error): Future.resolved(Err(error));
			};
	}

	/**
	 * Connects as `connect` does, through this thread's event pump (`EventPump.current`), for `await`. Throws where there is
	 * no pump. Dispose of the socket at the end, unless `onData` reads it.
	 */
	public static function connectAsync(host:String, port:Int,
			?options:TcpConnectOptions):Future<Result<TcpSocket, NativeKitError>>
		return connect(IoRouter.currentPump("TcpSocket.connectAsync"), host, port, options);

	/** Whether small writes are sent at once (`TCP_NODELAY`), as they are by default, or may wait to be joined. */
	public function setNoDelay(enabled:Bool):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_tcp_set_no_delay(owned.borrow(), enabled), "TcpSocket.setNoDelay");

	/** Has the system probe the peer after `seconds` of silence, to notice that it is gone; 0 turns that off. */
	public function setKeepAlive(seconds:Int):Result<Void, NativeKitError>
		return StreamSocket.answer(NativeKitIo.nk_tcp_set_keepalive(owned.borrow(), seconds), "TcpSocket.setKeepAlive");

	internal override function connected():Void {
		var info = infoNative();
		if (info == null)
			return;
		localAddress = NetAddress.reported(info.get_local());
		remoteAddress = NetAddress.reported(info.get_remote());
	}

	internal override function readInto(buffer:Bytes):Result<Null<Int>, NativeKitError> {
		var read = NativeKitIo.nk_tcp_read(owned.borrow(), buffer, buffer.length);
		return StreamSocket.readResult(read.status, read.out_read);
	}

	internal override function writeNative(bytes:Bytes):NativeResult
		return NativeKitIo.nk_tcp_write(owned.borrow(), bytes);

	internal override function shutdownNative():NativeResult
		return NativeKitIo.nk_tcp_shutdown(owned.borrow());

	internal override function infoNative():Null<NativeIoStreamInfo> {
		var info = NativeKitIo.nk_tcp_info_get(owned.borrow());
		return info.status == NativeResult.Ok ? info.out_info : null;
	}

	internal override function closeNative():Void
		_ = owned.close();
}
