package haxeon.http;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestInfo;
import nativekit.ffi.NativeKitNetTypes.HttpServerWsOpcode;
import nativekit.ffi.NativeKitNetTypes.OwnedHttpServerHandle;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.async.Supervisor;
import std.log.Field;
import std.log.Logger;

/**
 * NativeKit's HTTP/1.1 server built on a private libuv I/O loop and llhttp (ADR 0020).
 * Incoming requests are delivered through `events.poll()` to the registered `onRequest` handler, or with `await` to the
 * `onRequestAsync` and `onWebSocket` ones.
 */
class HttpServer implements Disposable {
	static final activeServers:Map<Int, HttpServer> = [];
	/** The requests NativeKit has not closed, by handle: NativeKit never gives two requests of a process the same one. */
	static final activeRequests:Map<Int, HttpServerRequest> = [];

	/** The delivery of an event that nothing in the program waits for. */
	static final settled:() -> Void = () -> {};

	/** The bound TCP port (populated even when created with `port = 0`). */
	public final port:Int;

	final shutdown:DisposalRegistration;
	var requestHandler:Null<(HttpServerRequest) -> Void> = null;
	/** What `onWebSocket` registered, by path; null without any. */
	var webSocketRoutes:Null<Map<String, (HttpServerRequest) -> Void>> = null;
	var errorHandler:Null<(HttpServerRequest, Exception) -> Void> = null;
	var disposed = false;

	/**
	 * The request `deliverArrived` is to hand to the program, from its event's decoding until the event is released. There is
	 * one at most: the pump delivers what it decoded before it decodes another event.
	 */
	var arrived:Null<HttpServerRequest> = null;
	/** Made once, so that a request makes no closure. */
	var deliverArrived:() -> Void = settled;

	function new(events:EventPump, final owned:OwnedHttpServerHandle, port:Int) {
		this.port = port;
		events.setHttpServerHandler(decodeEvent);
		shutdown = events.registerShutdown(dispose);
		deliverArrived = handArrived;
		activeServers.set(owned.borrow().rawValue, this);
	}

	/** Starts a native HTTP/1.1 server answering through `events`. Returns `Unsupported` on backends without a native I/O loop (e.g. Web). */
	public static function start(events:EventPump, ?options:HttpServerOptions):Result<HttpServer, NativeKitError> {
		if (events == null)
			throw BindingError.invalidArgument("HttpServer.start", "An HTTP server answers through an event pump");
		var nativeOptions = (options ?? HttpServerOptions()).nativeValue();
		var created = NativeKitNet.nk_http_server_create(nativeOptions);
		return NativeKitStatus.made(created.status, "HttpServer.start", NativeKit.nk_last_error(), () -> {
			var info = NativeKitNet.nk_http_server_info_get(created.out_server.borrow());
			NativeKitStatus.check(info.status, "HttpServer.start", NativeKit.nk_last_error());
			HttpServer(events, created.out_server, info.out_info.get_bound_port());
		});
	}

	/**
	 * Sets the callback for each incoming HTTP request, which it answers before it returns or gives to what will. This is the
	 * fast path: nothing is made for a request but the request, and what `handler` throws comes out of `EventPump.poll`. An
	 * `async` function belongs to `onRequestAsync`: here nothing would answer the request when it fails.
	 */
	public function onRequest(escaping handler:(HttpServerRequest) -> Void):Void {
		ensureLive();
		requestHandler = handler;
	}

	/**
	 * Sets the callback for each incoming HTTP request, in place of `onRequest`, to one that can `await` before it answers.
	 * Other requests are served meanwhile, so many calls of `handler` can be in progress.
	 *
	 * A handler that throws, or whose future is cancelled or stopped, ends its own request only: with a `500` if it had not
	 * answered. What it threw goes to `onError`. One that returns without an answer leaves the request open, for whatever it
	 * gave it to. A client that leaves does not end the handler: `HttpServerRequest.onClose` tells of it.
	 */
	public function onRequestAsync(escaping handler:(HttpServerRequest) -> Future<Void>):Void
		onRequest(request -> supervise(request, () -> handler(request)));

	/**
	 * Accepts WebSockets at `path`, which is compared with the whole of `HttpServerRequest.path`, and gives each to
	 * `handler`, with `options` for all of them. Other requests for the path go to the request handler, as do all those for
	 * paths without a handler, or get a `404` when there is none.
	 *
	 * The connection is closed when `handler` ends: with `1000`, or with `1011` when it threw, was cancelled or stopped. What
	 * it threw goes to `onError`. A client that does not offer the `options`' protocol gets a `400`.
	 *
	 * A page of any site can open a WebSocket with the user's cookies. A server that trusts those has to check the `Origin`
	 * header first: do that in `onRequestAsync`, and call `HttpServerRequest.upgradeWebSocket` there.
	 */
	public function onWebSocket(path:String, escaping handler:(HttpWebSocket) -> Future<Void>,
			?options:HttpWebSocketOptions):Void {
		ensureLive();
		var routes = webSocketRoutes ?? (webSocketRoutes = []);
		routes.set(path, request -> supervise(request, () -> serveWebSocket(request, handler, options)));
	}

	/**
	 * Sets the callback for what the handlers of `onRequestAsync` and `onWebSocket` throw, called once the request was
	 * ended. Without one, it is logged as an error (`std.log`).
	 */
	public function onError(escaping handler:(HttpServerRequest, Exception) -> Void):Void {
		ensureLive();
		errorHandler = handler;
	}

	/** Current number of active client connections on this server. */
	public function activeConnections():Int {
		ensureLive();
		var info = NativeKitNet.nk_http_server_info_get(owned.borrow());
		NativeKitStatus.check(info.status, "HttpServer.activeConnections", NativeKit.nk_last_error());
		return info.out_info.get_active_connections();
	}

	/** Stops listening, closes all client connections, and releases the native server handle. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		activeServers.remove(owned.borrow().rawValue);
		shutdown.detach();
		owned.close();
	}

	/** Whether this server has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("HttpServer", "The HTTP server has been disposed");
	}

	function handArrived():Void {
		var request = arrived, handler = requestHandler;
		arrived = null;
		if (request == null || disposed)
			return;
		var routes = webSocketRoutes;
		if (routes != null) {
			var route = request.isWebSocketUpgrade ? routes.get(request.path) : null;
			if (route != null) {
				route(request);
				return;
			}
			if (handler == null)
				_ = request.respondText(404, "Not Found");
		}
		if (handler != null)
			handler(request);
	}

	/** Runs `work`, which is to answer `request`, and ends the request if that fails. */
	function supervise(request:HttpServerRequest, work:() -> Future<Void>):Void {
		request.handledAsync = true;
		Supervisor.run(work, error -> {
			request.fail();
			report(request, error);
		}).onComplete(outcome -> switch outcome {
			case Success(_):
			case Failed(_), Cancelled, Stopped: request.fail();
		});
	}

	function report(request:HttpServerRequest, error:Exception):Void {
		var handler = errorHandler;
		if (handler != null)
			handler(request, error);
		else
			Logger("haxeon.http").error('a request handler failed: $error', [Field("path", request.path)]);
	}

	static async function serveWebSocket(request:HttpServerRequest, escaping handler:(HttpWebSocket) -> Future<Void>,
			options:Null<HttpWebSocketOptions>):Future<Void> {
		switch request.upgradeWebSocket(options) {
			case Ok(socket):
				await handler(socket);
				socket.finish(1000);
			case Err(_):
				_ = request.respondText(400, "Bad Request");
		}
	}

	/** Copies what the program needs of an HTTP server event, before the pump releases it, and answers how to deliver it. */
	static function decodeEvent(event:Event):() -> Void {
		var kind = event.get_kind();
		if (kind == EventKind.HttpServerRequest) {
			var server = activeServers.get(event.get_source().rawValue);
			if (server == null)
				return settled;
			var decoded = NativeKitNet.nk_http_server_event_request(event);
			if (decoded.status != NativeResult.Ok)
				return settled;
			var view:HttpServerRequestInfo = decoded.out_info;
			var request = HttpServerRequest(view);
			activeRequests.set(view.get_request().rawValue, request);
			server.arrived = request;
			return server.deliverArrived;
		}
		// The other events' source is their request.
		var key = event.get_source().rawValue;
		var request = activeRequests.get(key);
		if (request == null)
			return settled;
		if (kind == EventKind.HttpServerWsMessage) {
			var socket = request.webSocket;
			if (socket != null && socket.keepsMessages()) {
				socket.keep(event);
				return socket.settleReceive;
			}
			// Decoded even without a handler: it tells NativeKit that the message is no longer waiting.
			var decoded = NativeKitNet.nk_http_server_ws_event_message(event);
			if (decoded.status != NativeResult.Ok || socket == null)
				return settled;
			final receiver:HttpWebSocket = socket;
			var bytes = decoded.out_message.get_data_bytes();
			var isText = decoded.out_message.get_opcode() == HttpServerWsOpcode.Text;
			return () -> receiver.notifyMessage(bytes, isText);
		}
		if (kind == EventKind.HttpServerRequestClosed) {
			activeRequests.remove(key);
			var result = event.get_result();
			var socket = request.webSocket;
			if (socket != null) {
				final receiver:HttpWebSocket = socket;
				final closing:HttpServerRequest = request;
				var decoded = NativeKitNet.nk_http_server_ws_event_close(event);
				var known = decoded.status == NativeResult.Ok;
				var code = known ? decoded.out_info.get_status_code() : 1006;
				var reason = known ? HttpText.decodeAll(decoded.out_info.get_reason_bytes()) : "";
				return () -> {
					receiver.notifyClosed(code, reason, result);
					closing.notifyClosed(result);
				};
			}
			if (request.watchesClose()) {
				final closing:HttpServerRequest = request;
				return () -> closing.notifyClosed(result);
			}
			request.notifyClosed(result);
			return settled;
		}
		return kind == EventKind.HttpServerBodyData ? request.drainBody
			: kind == EventKind.HttpServerWriteDrain ? request.notifyDrain : settled;
	}
}
