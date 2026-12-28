package haxeon.http;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestHandle;
import nativekit.ffi.NativeKitNetTypes.HttpServerWsOpcode;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.async.Promise;
import std.bytes.Bytes;
import std.collections.Deque;

/**
 * A client's WebSocket (RFC 6455), from `HttpServerRequest.upgradeWebSocket`. Its handlers run in `EventPump.poll`, as the
 * request's do; set `onMessage` before the handler that upgraded the request returns, for messages without a handler are
 * dropped. Sending works from any thread. NativeKit answers Pings and the client's Close by itself.
 *
 * With `await`, `receiveAsync`, `sendTextAsync` and `sendBinaryAsync` take the place of handlers, on the thread that polls.
 * Messages then wait until they are received. NativeKit stops reading the client when
 * `HttpWebSocketOptions.receiveHighWaterBytes` of them do, so a program that receives slowly slows its client instead of
 * filling memory; it also hears of the client's Close only once it received what came before.
 */
class HttpWebSocket {
	/** Whether the connection ended. */
	public private(set) var closed = false;

	/** The code the connection ended with, as `onClose` tells it, or `0` before that. */
	public private(set) var closeCode = 0;

	/** The reason that came with `closeCode`, or an empty string. */
	public private(set) var closeReason = "";

	/** The request that was upgraded, for its headers and query. */
	public final request:HttpServerRequest;

	var messageHandler:Null<(Bytes, Bool) -> Void> = null;
	var drainHandler:Null<() -> Void> = null;
	var closeHandler:Null<(Int, String) -> Void> = null;

	/** Whether messages without a handler wait for `receiveAsync`, rather than being dropped. */
	var keeping:Bool;
	/**
	 * Copies of the events of the messages that wait. They are decoded only when received, for that is what tells NativeKit
	 * that a message no longer waits.
	 */
	final waiting = Deque<Event>();
	/** The `receiveAsync` that waits for a message. */
	var pendingReceive:Null<Promise<Result<Null<HttpWebSocketMessage>, NativeKitError>>> = null;
	/** The `sendTextAsync` and `sendBinaryAsync` calls that wait for room, in order. */
	final pendingSends:Array<PendingSend> = [];
	/** What broke the connection, once it is closed. */
	var failure:Null<NativeKitError> = null;

	@:allow(haxeon.http.HttpServerRequest)
	private function new(final handle:HttpServerRequestHandle, request:HttpServerRequest, keeping:Bool) {
		this.request = request;
		this.keeping = keeping;
	}

	/**
	 * Registers `handler(bytes, isText)` for each whole message, starting with those that wait for `receiveAsync`. A text's
	 * bytes are valid UTF-8.
	 */
	public function onMessage(escaping handler:(Bytes, Bool) -> Void):Void {
		messageHandler = handler;
		while (true) {
			switch takeWaiting() {
				case null: return;
				case Ok(Text(text)): handler(Bytes.ofString(text), true);
				case Ok(Binary(bytes)): handler(bytes, false);
				case Err(_):
			}
		}
	}

	/**
	 * The client's next message, for `await`, in the order they came. Null says that the connection was closed in order, by
	 * either side: `closeCode` and `closeReason` say how. One that was lost or broke the protocol is an `Err`.
	 *
	 * Messages that come between two calls wait. Those that come before the first one do too when `HttpServer.onRequestAsync`
	 * or `onWebSocketAsync` gave the request; after `onRequest`, call this before the handler returns. One call at a time, and
	 * not beside `onMessage`. Cancelling it loses no message.
	 */
	public function receiveAsync():Future<Result<Null<HttpWebSocketMessage>, NativeKitError>> {
		if (messageHandler != null || pendingReceive != null) {
			throw BindingError.invalidState("HttpWebSocket.receiveAsync",
				"Messages go to onMessage or to one receiveAsync at a time");
		}
		keeping = true;
		var next = nextReceived();
		if (next != null)
			return Future.resolved(next);
		var promise = Promise<Result<Null<HttpWebSocketMessage>, NativeKitError>>();
		var forget = () -> {
			if (pendingReceive == promise)
				pendingReceive = null;
		};
		promise.setControls(() -> {
			forget();
			promise.cancel();
		}, forget);
		pendingReceive = promise;
		return promise.future;
	}

	/**
	 * Sends a text message, for `await`: where `sendText` answers `Err(Busy)`, this waits for room. It settles when the
	 * message was taken to be sent, not when it arrived, so awaiting each call slows a program down to its client. Calls in
	 * progress send in order. Cancelling one that waits sends nothing. Await it before `close`.
	 */
	public function sendTextAsync(text:String):Future<Result<Void, NativeKitError>>
		return sendAsync(HttpServerWsOpcode.Text, Bytes.ofString(text), "HttpWebSocket.sendTextAsync");

	/** Sends a binary message, for `await`; otherwise as `sendTextAsync`. */
	public function sendBinaryAsync(bytes:Bytes):Future<Result<Void, NativeKitError>>
		return sendAsync(HttpServerWsOpcode.Binary, bytes, "HttpWebSocket.sendBinaryAsync");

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

	function sendAsync(opcode:HttpServerWsOpcode, bytes:Bytes,
			operation:String):Future<Result<Void, NativeKitError>> {
		if (pendingSends.length == 0) {
			var sent = send(opcode, bytes, operation);
			if (!sent.match(Err(Busy)))
				return Future.resolved(sent);
		}
		var pending = PendingSend(() -> send(opcode, bytes, operation));
		var forget = () -> _ = pendingSends.remove(pending);
		pending.promise.setControls(() -> {
			forget();
			pending.promise.cancel();
		}, forget);
		pendingSends.push(pending);
		return pending.promise.future;
	}

	/** Whether a message that comes now is to be kept for `receiveAsync`. */
	internal function keepsMessages():Bool
		return keeping && messageHandler == null;

	/** Copies the event of a message, which the pump releases, to the end of those that wait. */
	internal function keep(event:Event):Void {
		var copy = Event();
		copy.set_kind(event.get_kind());
		copy.set_source(event.get_source());
		copy.set_data_bytes(event.get_data_bytes());
		waiting.pushBack(copy);
	}

	/** The first message that waits, or null for none. */
	function takeWaiting():Null<Result<HttpWebSocketMessage, NativeKitError>> {
		var event = waiting.popFront();
		if (event == null)
			return null;
		var decoded = NativeKitNet.nk_http_server_ws_event_message(event);
		if (decoded.status != NativeResult.Ok)
			return Err(NativeKitStatus.reported(decoded.status, NativeKit.nk_last_error()));
		var bytes = decoded.out_message.get_data_bytes();
		return Ok(decoded.out_message.get_opcode() == HttpServerWsOpcode.Text ? Text(bytes.toString()) : Binary(bytes));
	}

	/** What there is for `receiveAsync`, or null for nothing yet. */
	function nextReceived():Null<Result<Null<HttpWebSocketMessage>, NativeKitError>> {
		var message = takeWaiting();
		if (message != null) {
			return switch message {
				case Ok(value): Ok(value);
				case Err(error): Err(error);
			};
		}
		if (!closed)
			return null;
		var error = failure;
		return error == null ? Ok(null) : Err(error);
	}

	/** Gives the `receiveAsync` in progress what there is for it. */
	internal function settleReceive():Void {
		var receiving = pendingReceive;
		if (receiving == null)
			return;
		var next = nextReceived();
		if (next == null)
			return;
		pendingReceive = null;
		receiving.complete(next);
	}

	/** Closes the connection for a handler that ended, unless it is closed or closing. What still comes is dropped. */
	internal function finish(code:Int):Void {
		keeping = false;
		// NativeKit reads on, up to the client's Close, only if nothing waits.
		while (takeWaiting() != null) {}
		_ = close(code);
	}

	internal function notifyMessage(bytes:Bytes, isText:Bool):Void
		if (messageHandler != null)
			messageHandler(bytes, isText);

	/** Room to send: for the calls that wait first, then for the program. */
	internal function notifyDrain():Void {
		var thrown:Null<Exception> = null;
		while (pendingSends.length > 0) {
			var next = pendingSends[0], sent = next.send();
			if (sent.match(Err(Busy)))
				break;
			pendingSends.shift();
			// The others go on: NativeKit announces nothing before another message was refused.
			try next.promise.complete(sent) catch (error:Exception) {
				thrown = thrown ?? error;
			}
		}
		if (pendingSends.length == 0 && drainHandler != null)
			drainHandler();
		if (thrown != null)
			throw thrown;
	}

	internal function notifyClosed(code:Int, reason:String, result:NativeResult):Void {
		closed = true;
		closeCode = code;
		closeReason = reason;
		failure = result != NativeResult.Ok ? NativeKitStatus.reported(result, "") : code == 1006
			? Network(Closed) : null;
		var sends = pendingSends.splice(0, pendingSends.length);
		var thrown:Null<Exception> = null;
		try settleReceive() catch (error:Exception) {
			thrown = error;
		}
		for (pending in sends) {
			try pending.promise.complete(Err(failure ?? Network(Closed))) catch (error:Exception) {
				thrown = thrown ?? error;
			}
		}
		if (closeHandler != null)
			closeHandler(code, reason);
		if (thrown != null)
			throw thrown;
	}
}

/** One `sendTextAsync` or `sendBinaryAsync` that waits. */
private class PendingSend {
	public final promise = Promise<Result<Void, NativeKitError>>();

	public function new(@:escaping public final send:() -> Result<Void, NativeKitError>) {}
}
