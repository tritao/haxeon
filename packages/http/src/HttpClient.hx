package haxeon.http;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitNet;
import nativekit.ffi.NativeKitNetConstants;
import nativekit.ffi.NativeKitNetTypes.HttpClientOptions;
import nativekit.ffi.NativeKitNetTypes.OwnedHttpClientHandle;
import nativekit.ffi.NativeKitTypes.Event;
import std.async.Future;

/**
 * NativeKit's HTTP client. `send` answers a future of the whole response, and `exchange` the request in flight, both of
 * which the event pump settles as NativeKit reports; nothing blocks. Disposing it ends the requests in flight as cancelled.
 */
class HttpClient implements Disposable {
	static final activeExchanges:Map<String, HttpExchange> = [];

	final exchanges:Array<HttpExchange> = [];
	final shutdown:DisposalRegistration;
	var disposed = false;

	function new(final events:EventPump, final owned:OwnedHttpClientHandle) {
		events.setHttpHandler(decodeEvent);
		shutdown = events.registerShutdown(abandonAll);
	}

	/**
	 * A client answering through `events`; `allowHttp` admits plain HTTP, as for a local server. `Unsupported` where
	 * the platform has no HTTP client.
	 */
	public static function create(events:EventPump, allowHttp:Bool = false):Result<HttpClient, NativeKitError> {
		if (events == null)
			throw BindingError.invalidArgument("HttpClient.create", "An HTTP client answers through an event pump");
		var options = HttpClientOptions();
		if (allowHttp)
			options.set_flags(NativeKitNetConstants.NK_HTTP_CLIENT_ALLOW_HTTP);
		var created = NativeKitNet.nk_http_client_create(options);
		return NativeKitStatus.made(created.status, "HttpClient.create", NativeKit.nk_last_error(),
			() -> HttpClient(events, created.out_client));
	}

	/**
	 * Sends `request` and answers its finished response. Cancelling the future stops the request. Throws a `BindingError` for
	 * a request NativeKit refuses, such as one with no valid URL, and for a streaming one, whose body only `exchange` gives.
	 */
	public function send(request:HttpRequest):Future<Result<HttpResponse, NativeKitError>> {
		if (request != null && request.streaming) {
			throw BindingError.invalidArgument("HttpClient.send",
				"The body of a streaming request comes to an HttpExchange: use HttpClient.exchange");
		}
		return start(request, "HttpClient.send").complete;
	}

	/**
	 * Sends `request` and answers the exchange in flight, for its headers before its body, its progress, and the pieces of a
	 * streaming request's body. Throws as `send` does for a request NativeKit refuses.
	 */
	public function exchange(request:HttpRequest):HttpExchange
		return start(request, "HttpClient.exchange");

	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		shutdown.detach();
		abandonAll();
		owned.close();
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function start(request:HttpRequest, operation:String):HttpExchange {
		ensureLive(operation);
		if (request == null || request.url == null || request.url.length == 0)
			throw BindingError.invalidArgument(operation, "An HTTP request needs a URL");
		if (!request.timeoutSeconds.isFinite() || request.timeoutSeconds < 0 || request.timeoutSeconds > 2147483) {
			throw BindingError.invalidArgument(operation,
				"An HTTP timeout is 0 or a positive number of seconds");
		}
		var started = NativeKitNet.nk_http_request(owned.borrow(), request.nativeValue());
		NativeKitStatus.check(started.status, operation, NativeKit.nk_last_error());
		var exchange = HttpExchange(started.out_request, request.streaming ? started.out_stream : null, forget);
		exchanges.push(exchange);
		activeExchanges.set(exchange.key(), exchange);
		return exchange;
	}

	function abandonAll():Void {
		for (exchange in exchanges.copy())
			exchange.abandon();
	}

	function forget(exchange:HttpExchange):Void {
		exchanges.remove(exchange);
		if (activeExchanges.get(exchange.key()) == exchange)
			activeExchanges.remove(exchange.key());
	}

	function ensureLive(operation:String):Void {
		if (disposed)
			throw BindingError.disposed(operation, "The HTTP client has been disposed");
	}

	static function decodeEvent(event:Event):Null<() -> Void> {
		var signal = HttpEventDecoder.decode(event);
		var exchange = activeExchanges.get(HttpEventDecoder.requestKey(signal));
		if (exchange == null)
			return null;
		final target:HttpExchange = exchange;
		return () -> target.receive(signal);
	}
}
