package haxeon.http;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import nativekit.ffi.NativeKitNetTypes.HttpServerFileFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerFileOptions;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestHandle;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestInfo;
import nativekit.ffi.NativeKitNetTypes.HttpServerResponse;
import nativekit.ffi.NativeKitNetTypes.HttpServerStreamFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerStreamOptions;
import nativekit.ffi.NativeKitNetTypes.NativeHttpHeader;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.bytes.Bytes;
import std.bytes.BytesView;

/**
 * One incoming HTTP/1.1 request received by `HttpServer`. Inspect metadata, pull request body chunks with backpressure,
 * and answer with a whole response, a streamed/SSE response, a zero-copy ranged file response, or a WebSocket.
 *
 * It holds copies of what the client sent, so it can be kept and answered at any later time, from any thread. Answering is
 * `Err(Network(Closed))` once the client has gone, or the request was answered and is over.
 */
class HttpServerRequest {
	static inline final ReadChunk = 16384;
	/** What `onBodyView` reads at a time: all that NativeKit holds of a body by default (`bodyBufferBytes`). */
	static inline final ViewChunk = 65536;

	/** The bytes of one header's entry in `headerTable`. */
	static inline final HeaderEntry = 32;

	/** The HTTP method. */
	public final method:HttpMethod;

	/** The raw request target (path and optional query). */
	public final target:String;

	/** The path component of `target`. */
	public final path:String;

	/** The query component of `target`, or empty string when absent. `queryValue` finds one value in it. */
	public var query:String {
		get return decodedQuery ?? (decodedQuery = afterPath());
	}

	/** Copied request headers. They are decoded at the first use, which may be after the request's handler returned. */
	public var headers:Array<HttpHeader> {
		get return decodedHeaders ?? (decodedHeaders = decodeHeaders());
	}

	/** Client IP address literal. */
	public var remoteAddress:String {
		get return decodedRemoteAddress ?? (decodedRemoteAddress = HttpText.decodeAll(remoteAddressBytes));
	}

	/** Client TCP port. */
	public final remotePort:Int;

	/** Whether the client asked for HTTP/1.1 keep-alive. */
	public final keepAlive:Bool;

	/** Whether this request carries a body. */
	public final hasBody:Bool;

	/** Declared Content-Length, or `-1` when unknown (chunked). */
	public final contentLength:Int64;

	/** Whether this is a valid WebSocket opening handshake, which `upgradeWebSocket` accepts. */
	public final isWebSocketUpgrade:Bool;

	var decodedQuery:Null<String> = null;
	final remoteAddressBytes:Bytes;
	var decodedRemoteAddress:Null<String> = null;

	/**
	 * NativeKit's header table, copied from the event, which is gone once the handler runs: for each header the offset and
	 * size of its name and of its value, 8 bytes each, then the text (`nk_http_server_request_info.headers`). It is read
	 * here rather than by NativeKit because a call for a header costs more than the search for it.
	 */
	final headerTable:Bytes;
	final headerCount:Int;
	var decodedHeaders:Null<Array<HttpHeader>> = null;

	final handle:HttpServerRequestHandle;
	var scratch:Null<Bytes> = null;
	var bodyEnded = false;
	var bodyHandler:Null<(Bytes, Bool) -> Void> = null;
	/** What `onBodyView` registered, in place of `bodyHandler`. */
	var viewHandler:Null<(BytesView, Bool) -> Void> = null;
	/** What the chunks `viewHandler` is lent are read into: not `scratch`, which `readBodyChunk` may fill meanwhile. */
	var viewBuffer:Null<Bytes> = null;
	/** Whether `viewHandler` has a view of `viewBuffer`, which nothing may read into until it returns. */
	var lending = false;
	var drainHandler:Null<() -> Void> = null;
	var closeHandler:Null<(NativeResult) -> Void> = null;
	var closed = false;
	/** Whether a streamed response was begun and not ended. */
	var streaming = false;
	/** What the request was upgraded to. */
	internal var webSocket:Null<HttpWebSocket> = null;
	/** Whether an async handler has the request, whose WebSocket then keeps the messages that come between two `await`s. */
	internal var handledAsync = false;

	/** Copies what `view`, which points into the event, says of the request. */
	@:allow(haxeon.http.HttpServer)
	private function new(view:HttpServerRequestInfo) {
		handle = view.get_request();
		method = view.get_method();
		var bytes = view.get_target_bytes();
		target = HttpText.decodeAll(bytes);
		// NativeKit already found the query delimiter. Its byte offset applies to the
		// original bytes, including when a malformed target was decoded as Latin-1.
		var size = view.get_path_size();
		if (size == bytes.length) {
			path = target;
		} else if (target.byteLength() == bytes.length) {
			path = target.slice(target.startIndex(), target.utf8Bytes().textIndex(size));
		} else {
			var mark = target.find("?");
			path = mark == null ? target : target.slice(target.startIndex(), mark);
		}
		remoteAddressBytes = view.get_remote_address_bytes();
		remotePort = view.get_remote_port();
		headerTable = view.get_headers_bytes();
		headerCount = view.get_header_count();
		var flags = view.get_flags();
		keepAlive = flags.contains(HttpServerRequestFlags.KeepAlive);
		hasBody = flags.contains(HttpServerRequestFlags.HasBody);
		isWebSocketUpgrade = flags.contains(HttpServerRequestFlags.Websocket);
		contentLength = view.get_content_length();
	}

	/** Returns the first header value matching `name` (case-insensitive), or null if absent. */
	public function headerValue(name:String):Null<String> {
		var decoded = decodedHeaders;
		if (decoded != null) {
			var lower = name.toLowerCase();
			return decoded.find(header -> header.name.toLowerCase() == lower)?.value;
		}
		var wanted = name.utf8Bytes();
		for (index in 0...headerCount) {
			if (headerTable.getInt32(index * HeaderEntry + 8) == wanted.length
				&& HttpText.sameName(headerTable, headerTable.getInt32(index * HeaderEntry), wanted)) {
				return headerText(index, 16);
			}
		}
		return null;
	}

	/**
	 * Returns the first value `query` has for `name`, or null if absent. As in a form, `+` is a space and `%XX` a byte; a
	 * value whose escapes do not decode is returned as it was sent.
	 */
	public function queryValue(name:String):Null<String>
		return HttpText.queryValue(target, path.byteLength() + 1, name);

	function afterPath():String
		return target.splitOnce("?")?.after ?? "";

	function decodeHeaders():Array<HttpHeader>
		return [for (index in 0...headerCount) HttpHeader(headerText(index, 0), headerText(index, 16))];

	/** The text whose offset and size are at byte `field` of a header's entry. The high halves of both are always zero. */
	function headerText(index:Int, field:Int):String {
		var entry = index * HeaderEntry + field;
		return HttpText.decode(headerTable, headerTable.getInt32(entry), headerTable.getInt32(entry + 8));
	}

	/**
	 * Registers `handler(chunk, eof)` to pull request body chunks as they arrive and immediately drains any buffered bytes.
	 * Each chunk is a copy of its own, which may be kept. It takes the place of `onBodyView`.
	 */
	public function onBodyData(escaping handler:(Bytes, Bool) -> Void):Void {
		bodyHandler = handler;
		viewHandler = null;
		bodyEnded = false;
		drainBody();
	}

	/**
	 * As `onBodyData`, but each chunk is lent: a view of a buffer the request reads every chunk into, so that a body of any
	 * size is read without an allocation or a copy for each. A view is good until `handler` returns; `toBytes()` or `copyTo`
	 * keeps what is needed longer. It takes the place of `onBodyData`.
	 */
	public function onBodyView(escaping handler:(BytesView, Bool) -> Void):Void {
		viewHandler = handler;
		bodyHandler = null;
		bodyEnded = false;
		drainBody();
	}

	/** Registers `handler` to fire when a backpressured streamed response becomes writable again. */
	public function onWriteDrain(escaping handler:() -> Void):Void
		drainHandler = handler;

	/** Registers `handler` to fire when the request completes, aborts, or disconnects. */
	public function onClose(escaping handler:(NativeResult) -> Void):Void
		closeHandler = handler;

	/** Reads up to `maxBytes` currently buffered request body bytes without blocking (`null` means would-block; 0-length bytes means EOF). */
	public function readBodyChunk(maxBytes:Int = ReadChunk):Result<Null<Bytes>, NativeKitError> {
		var buffer = maxBytes == ReadChunk
			? (scratch ?? (scratch = Bytes.alloc(readSize(ReadChunk)))) : Bytes.alloc(maxBytes);
		var read = NativeKitNet.nk_http_server_body_read(handle, buffer, buffer.length);
		if (read.status == NativeResult.HttpWouldBlock)
			return Ok(null);
		if (read.status != NativeResult.Ok)
			return Err(NativeKitStatus.reported(read.status, NativeKit.nk_last_error()));
		var count = read.out_read.toInt();
		return Ok(count <= 0 ? Bytes.alloc(0) : buffer.sub(0, count));
	}

	/** The bytes to read at a time: `most`, or what the body has where that is less. At least one, as zero reads nothing. */
	function readSize(most:Int):Int
		return contentLength >= 0 && contentLength < most ? contentLength.toInt().max(1) : most;

	/** Sends a complete HTTP response with optional `body` and `headers`. */
	public function respond(statusCode:Int, ?body:Bytes,
			?responseHeaders:Array<HttpHeader>):Result<Void, NativeKitError> {
		var response = HttpServerResponse();
		response.set_status_code(statusCode);
		if (responseHeaders != null && responseHeaders.length > 0)
			response.set_headers(encodeHeaders(responseHeaders));
		if (body != null && body.length > 0)
			response.set_body_bytes(body);
		var status = NativeKitNet.nk_http_server_respond(handle, response);
		return answer(status, "HttpServerRequest.respond");
	}

	/** Sends a UTF-8 text response. */
	public function respondText(statusCode:Int, text:String,
			contentType:String = "text/plain; charset=utf-8"):Result<Void, NativeKitError>
		return answer(HttpTextReply.send(handle, statusCode, text, contentType), "HttpServerRequest.respondText");

	/** Serves a local file on the I/O thread using zero-copy `sendfile` where supported, optionally honoring HTTP `Range`. */
	public function respondFile(filePath:String, honorRange:Bool = true,
			?contentType:String, ?responseHeaders:Array<HttpHeader>):Result<Void, NativeKitError> {
		var options = HttpServerFileOptions();
		if (honorRange)
			options.set_flags(HttpServerFileFlags.HonorRange);
		options.set_file_path(filePath);
		if (contentType != null)
			options.set_content_type(contentType);
		if (responseHeaders != null && responseHeaders.length > 0)
			options.set_headers(encodeHeaders(responseHeaders));
		options.set_length(Int64.fromHalves(-1, -1));
		var status = NativeKitNet.nk_http_server_respond_file(handle, options);
		return answer(status, "HttpServerRequest.respondFile");
	}

	/** Starts a streamed response (chunked transfer encoding, or Server-Sent Events when `sse` is true). */
	public function beginStream(statusCode:Int = 200, sse:Bool = false,
			?responseHeaders:Array<HttpHeader>):Result<Void, NativeKitError> {
		var options = HttpServerStreamOptions();
		options.set_status_code(statusCode);
		options.set_flags(sse ? HttpServerStreamFlags.Sse : HttpServerStreamFlags.Chunked);
		options.set_content_length(Int64.fromHalves(-1, -1));
		if (responseHeaders != null && responseHeaders.length > 0)
			options.set_headers(encodeHeaders(responseHeaders));
		var status = NativeKitNet.nk_http_server_stream_begin(handle, options);
		if (status == NativeResult.Ok)
			streaming = true;
		return answer(status, "HttpServerRequest.beginStream");
	}

	/** Writes `chunk` to an active response stream; returns `Err(Busy)` when backpressured. */
	public function writeStream(chunk:Bytes):Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_stream_write(handle, chunk);
		return answer(status, "HttpServerRequest.writeStream");
	}

	/** Sends one formatted Server-Sent Event frame on an active SSE stream. */
	public function sendSse(data:String, ?eventName:String, ?eventId:String):Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_sse_send(handle, eventName, eventId, data);
		return answer(status, "HttpServerRequest.sendSse");
	}

	/** Finishes an active response stream. */
	public function endStream():Result<Void, NativeKitError> {
		var status = NativeKitNet.nk_http_server_stream_end(handle);
		if (status == NativeResult.Ok)
			streaming = false;
		return answer(status, "HttpServerRequest.endStream");
	}

	/**
	 * Answers the request with `101 Switching Protocols` and makes its connection a WebSocket. It is `Err(InvalidData)` for
	 * a request without `isWebSocketUpgrade`, and `Err(NotFound)` when the client did not offer `options.protocol`: the
	 * request is then still to be answered. A page of any site can open a WebSocket with the user's cookies, so a server
	 * that trusts those checks the `Origin` header first.
	 */
	public function upgradeWebSocket(?options:HttpWebSocketOptions):Result<HttpWebSocket, NativeKitError> {
		var status = NativeKitNet.nk_http_server_upgrade_websocket(handle,
			(options ?? HttpWebSocketOptions()).nativeValue());
		return switch answer(status, "HttpServerRequest.upgradeWebSocket") {
			case Ok(_):
				var socket = HttpWebSocket(handle, this, handledAsync);
				webSocket = socket;
				Ok(socket);
			case Err(error): Err(error);
		};
	}

	/** Aborts the request and closes its client connection. */
	public function abort():Void {
		if (!closed) {
			closed = true;
			NativeKitNet.nk_http_server_request_abort(handle);
		}
	}

	/**
	 * Ends the request for a handler that failed: with a `500` if nothing was answered yet. A stream left without its end is
	 * cut off, which its client can tell from a whole one, and a WebSocket closed with `1011`.
	 */
	internal function fail():Void {
		var socket = webSocket;
		if (socket != null) {
			socket.finish(1011);
			return;
		}
		var status = HttpTextReply.send(handle, 500, "Internal Server Error", "text/plain; charset=utf-8");
		if (status == NativeResult.ErrorInvalidRequest && streaming)
			NativeKitNet.nk_http_server_request_abort(handle);
	}

	/**
	 * `Ok()`, or the failure `status` is. NativeKit's message is a string to copy, so only a failure asks for it. The handle
	 * ends with the request, which its client can end at any time: that is a closed connection, not a mistake.
	 */
	static function answer(status:NativeResult, operation:String):Result<Void, NativeKitError>
		return switch status {
			case NativeResult.Ok: Ok();
			case NativeResult.ErrorInvalidHandle: Err(Network(Closed));
			case _: Err(NativeKitStatus.error(status, operation, NativeKit.nk_last_error()));
		};

	internal function drainBody():Void {
		// The body's end can be read before NativeKit's event for it comes, which then has nothing more to tell.
		if (closed || bodyEnded)
			return;
		if (viewHandler != null) {
			drainViews();
			return;
		}
		if (bodyHandler == null)
			return;
		var handler = bodyHandler;
		// `bodyEnded` is also what a handler that registered another may find, when that one has read the rest.
		while (!closed && !bodyEnded) {
			switch readBodyChunk() {
				case Ok(null): return;
				case Ok(chunk):
					if (chunk == null)
						return;
					if (chunk.length == 0) {
						bodyEnded = true;
						handler(chunk, true);
						return;
					}
					handler(chunk, false);
				case Err(_):
					return;
			}
		}
	}

	/** `drainBody` for `viewHandler`. */
	function drainViews():Void {
		// A handler that polls for events comes back here: the drain that lent it its view goes on when it returns.
		if (lending)
			return;
		var buffer = viewBuffer ?? (viewBuffer = Bytes.alloc(readSize(ViewChunk)));
		lending = true;
		defer lending = false;
		while (!closed && !bodyEnded) {
			// Asked each time, as a handler may register another.
			var handler = viewHandler;
			if (handler == null)
				break;
			var read = NativeKitNet.nk_http_server_body_read(handle, buffer, buffer.length);
			// Nothing more for now, or the request failed, which its close tells.
			if (read.status != NativeResult.Ok)
				return;
			var count = read.out_read.toInt();
			bodyEnded = count <= 0;
			handler(buffer.view(0, bodyEnded ? 0 : count), bodyEnded);
		}
	}

	/** Whether anything waits to hear that the request closed. */
	internal function watchesClose():Bool
		return closeHandler != null;

	internal function notifyDrain():Void {
		if (closed)
			return;
		webSocket?.notifyDrain();
		if (drainHandler != null)
			drainHandler();
	}

	internal function notifyClosed(result:NativeResult):Void {
		if (closed)
			return;
		closed = true;
		if (closeHandler != null)
			closeHandler(result);
	}

	internal static function encodeHeaders(list:Array<HttpHeader>):Array<NativeHttpHeader>
		return [for (field in list) {
			var header = NativeHttpHeader();
			header.set_name_bytes(Bytes.ofString(field.name));
			header.set_value_bytes(Bytes.ofString(field.value));
			header;
		}];
}
