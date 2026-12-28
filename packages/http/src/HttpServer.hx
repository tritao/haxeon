package haxeon.http;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventBytes;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerRequestInfo;
import nativekit.ffi.NativeKitNetTypes.NativeHttpHeader;
import nativekit.ffi.NativeKitNetTypes.OwnedHttpServerHandle;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;

/**
 * NativeKit's HTTP/1.1 server built on a private libuv I/O loop and llhttp (ADR 0020).
 * Incoming requests are delivered through `events.poll()` to the registered `onRequest` handler.
 */
class HttpServer implements Disposable {
	static final activeServers:Map<Int, HttpServer> = [];
	static final activeRequests:Map<String, HttpServerRequest> = [];

	/** The bound TCP port (populated even when created with `port = 0`). */
	public final port:Int;

	final shutdown:DisposalRegistration;
	var requestHandler:Null<(HttpServerRequest) -> Void> = null;
	var disposed = false;

	function new(events:EventPump, final owned:OwnedHttpServerHandle, port:Int) {
		this.port = port;
		events.setHttpServerHandler(decodeEvent);
		shutdown = events.registerShutdown(dispose);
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

	/** Sets the callback invoked for each incoming HTTP request. */
	public function onRequest(escaping handler:(HttpServerRequest) -> Void):Void {
		ensureLive();
		requestHandler = handler;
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

	static function decodeEvent(event:Event):Null<() -> Void> {
		var kind = event.get_kind();
		var requestKey = '${event.get_request_id()}';
		if (kind == EventKind.HttpServerRequest) {
			var server = activeServers.get(event.get_source().rawValue);
			if (server == null)
				return null;
			var decoded = NativeKitNet.nk_http_server_event_request(event);
			if (decoded.status != NativeResult.Ok)
				return null;
			var view:HttpServerRequestInfo = decoded.out_info;
			var target = EventBytes.readUtf8Slice(view.get_target_bytes(), 0, view.get_target_size(), 0) ?? "";
			var path = EventBytes.readUtf8Slice(view.get_path_bytes(), 0, view.get_path_size(), 0) ?? "";
			var query = EventBytes.readUtf8Slice(view.get_query_bytes(), 0, view.get_query_size(), 0) ?? "";
			var remote = EventBytes.readUtf8Slice(view.get_remote_address_bytes(), 0,
				view.get_remote_address_size(), 0) ?? "";
			var headers:Array<HttpHeader> = [];
			for (index in 0...view.get_header_count()) {
				var hdrRes = NativeKitNet.nk_http_server_request_header(view, index);
				if (hdrRes.status != NativeResult.Ok)
					continue;
				var hdr:NativeHttpHeader = hdrRes.out_header;
				var name = EventBytes.readUtf8Slice(hdr.get_name_bytes(), 0, hdr.get_name_size(), 0);
				var value = EventBytes.readUtf8Slice(hdr.get_value_bytes(), 0, hdr.get_value_size(), 0);
				if (name != null && value != null)
					headers.push(HttpHeader(name, value));
			}
			var flags = view.get_flags();
			var request = HttpServerRequest(view.get_request(), view.get_method(),
				target, path, query, headers, remote, view.get_remote_port(),
				(flags & HttpServerRequestFlags.KeepAlive) != HttpServerRequestFlags.empty(),
				(flags & HttpServerRequestFlags.HasBody) != HttpServerRequestFlags.empty(),
				view.get_content_length());
			activeRequests.set(requestKey, request);
			final targetServer = server;
			return () -> {
				if (targetServer.requestHandler != null && !targetServer.disposed)
					targetServer.requestHandler(request);
			};
		}
		var req = activeRequests.get(requestKey);
		if (req == null)
			return null;
		final targetReq = req;
		if (kind == EventKind.HttpServerBodyData)
			return () -> targetReq.drainBody();
		if (kind == EventKind.HttpServerWriteDrain)
			return () -> targetReq.notifyDrain();
		if (kind == EventKind.HttpServerRequestClosed) {
			var result = event.get_result();
			activeRequests.remove(requestKey);
			return () -> targetReq.notifyClosed(result);
		}
		return null;
	}
}
