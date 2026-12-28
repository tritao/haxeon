package haxeon.http;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestHandle;
import nativekit.ffi.NativeKitNetTypes.HttpServerWsOpcode;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;

/**
 * A client's WebSocket (RFC 6455), from `HttpServerRequest.upgradeWebSocket`. Its handlers run in `EventPump.poll`, as the
 * request's do; set `onMessage` before the handler that upgraded the request returns, for messages without a handler are
 * dropped. Sending works from any thread. NativeKit answers Pings and the client's Close by itself.
 */
class HttpWebSocket {
	/** Whether the connection ended. */
	public private(set) var closed = false;

	var messageHandler:Null<(Bytes, Bool) -> Void> = null;
	var drainHandler:Null<() -> Void> = null;
	var closeHandler:Null<(Int, String) -> Void> = null;

	@:allow(haxeon.http.HttpServerRequest)
	private function new(final handle:HttpServerRequestHandle) {}

	/** Registers `handler(bytes, isText)` for each whole message. A text's bytes are valid UTF-8. */
	public function onMessage(escaping handler:(Bytes, Bool) -> Void):Void
		messageHandler = handler;

	/** Registers `handler` to fire when sending is possible again after it answered `Err(Busy)`. */
	public function onWriteDrain(escaping handler:() -> Void):Void
		drainHandler = handler;

	/**
	 * Registers `handler(code, reason)` for the end of the connection. The code is the client's, `1005` when it gave none,
	 * `1006` when the connection was lost without a Close, or the one NativeKit failed the connection with: `1002` for a
	 * protocol error, `1007` for text that is not UTF-8, `1009` for a message over the limit.
	 */
	public function onClose(escaping handler:(Int, String) -> Void):Void
		closeHandler = handler;

	/** Sends a text message. `Err(Busy)` says it was not queued because the client reads too slowly: see `onWriteDrain`. */
	public function sendText(text:String):Result<Void, NativeKitError>
		return send(HttpServerWsOpcode.Text, Bytes.ofString(text), "HttpWebSocket.sendText");

	/** Sends a binary message; otherwise as `sendText`. */
	public function sendBinary(bytes:Bytes):Result<Void, NativeKitError>
		return send(HttpServerWsOpcode.Binary, bytes, "HttpWebSocket.sendBinary");

	/** Sends a Ping with up to 125 bytes. Its Pong is not reported; `HttpWebSocketOptions.pingIntervalMs` finds lost clients. */
	public function ping(?bytes:Bytes):Result<Void, NativeKitError>
		return answer(NativeKitNet.nk_http_server_ws_ping(handle, bytes ?? Bytes.alloc(0)), "HttpWebSocket.ping");

	/**
	 * Starts the closing handshake, after what was sent already. `onClose` follows once the client answered, or after five
	 * seconds. `code` is `1000` to `1003`, `1007` to `1014` or `3000` to `4999`, and `reason` has up to 123 bytes;
	 * others throw.
	 */
	public function close(code:Int = 1000, reason:String = ""):Result<Void, NativeKitError>
		return answer(NativeKitNet.nk_http_server_ws_close(handle, code, Bytes.ofString(reason)),
			"HttpWebSocket.close");

	function send(opcode:HttpServerWsOpcode, bytes:Bytes, operation:String):Result<Void, NativeKitError>
		return answer(NativeKitNet.nk_http_server_ws_send(handle, opcode, bytes), operation);

	/** The handle ends with the connection, maybe before the program hears of it: that too is a closed connection. */
	static function answer(status:NativeResult, operation:String):Result<Void, NativeKitError>
		return switch status {
			case NativeResult.Ok: Ok();
			case NativeResult.ErrorInvalidHandle:
				Err(NativeKitStatus.error(NativeResult.HttpServerClosed, operation, "WebSocket is closed"));
			case _: Err(NativeKitStatus.error(status, operation, NativeKit.nk_last_error()));
		};

	internal function notifyMessage(bytes:Bytes, isText:Bool):Void
		if (messageHandler != null)
			messageHandler(bytes, isText);

	internal function notifyDrain():Void
		if (drainHandler != null)
			drainHandler();

	internal function notifyClosed(code:Int, reason:String):Void {
		closed = true;
		if (closeHandler != null)
			closeHandler(code, reason);
	}
}
