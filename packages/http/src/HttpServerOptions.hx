package haxeon.http;

import nativekit.ffi.NativeKitNetTypes.HttpServerFlags;
import nativekit.ffi.NativeKitNetTypes.HttpServerOptions as NativeHttpServerOptions;

/** Configuration for starting a native `HttpServer` (ADR 0020). Zero leaves each limit at NativeKit's default. */
class HttpServerOptions {
	/** IPv4 or IPv6 literal to bind (null defaults to `"127.0.0.1"`). */
	public var bindHost:Null<String> = null;

	/** TCP port to listen on; `0` requests an OS-assigned ephemeral port. */
	public var port:Int = 0;

	/**
	 * Shares `port` with every server of the same user that asks for it too, so that a program can run a process for each
	 * core: the kernel spreads new connections over them. Start one with port `0` and give the others its `HttpServer.port`.
	 * Only Linux, Android and FreeBSD do that. Elsewhere this has no effect: the first server takes the port, and `start`
	 * fails for another as for any port in use.
	 */
	public var reusePort:Bool = false;

	/** Listen backlog (`0` uses NativeKit's default). */
	public var backlog:Int = 0;

	/** Maximum concurrent client connections (`0` uses NativeKit's default). */
	public var maxConnections:Int = 0;

	/** Maximum request-line URL bytes (`0` uses NativeKit's default). */
	public var maxRequestLineBytes:Int = 0;

	/** Maximum total header bytes (`0` uses NativeKit's default). */
	public var maxHeaderBytes:Int = 0;

	/** Maximum header field count (`0` uses NativeKit's default). */
	public var maxHeaderCount:Int = 0;

	/** Maximum request body bytes (`0` uses NativeKit's default). */
	public var maxBodyBytes:Int64 = 0;

	/** Per-request bounded pull-stream buffer size in bytes (`0` uses NativeKit's default). */
	public var bodyBufferBytes:Int64 = 0;

	/** Per-connection streamed write high-water mark in bytes (`0` uses NativeKit's default). */
	public var responseHighWaterBytes:Int64 = 0;

	/** Header receive timeout in milliseconds (`0` uses NativeKit's default). */
	public var headerTimeoutMs:Int = 0;

	/** Keep-alive idle timeout in milliseconds (`0` uses NativeKit's default). */
	public var idleTimeoutMs:Int = 0;

	/** Request body progress timeout in milliseconds (`0` uses NativeKit's default). */
	public var bodyTimeoutMs:Int = 0;

	/** Default Server-Sent Events keep-alive comment interval in milliseconds (`0` disables comments). */
	public var sseKeepAliveMs:Int = 0;

	/** Creates default HTTP server options bound to `bindHost` and `port`. */
	public function new(?bindHost:String, port:Int = 0) {
		this.bindHost = bindHost;
		this.port = port;
	}

	internal function nativeValue():NativeHttpServerOptions {
		var native = NativeHttpServerOptions();
		if (bindHost != null && bindHost.length > 0)
			native.set_bind_host(bindHost);
		if (port > 0)
			native.set_port(port);
		if (reusePort)
			native.set_flags(HttpServerFlags.ReusePort);
		if (backlog > 0)
			native.set_backlog(backlog);
		if (maxConnections > 0)
			native.set_max_connections(maxConnections);
		if (maxRequestLineBytes > 0)
			native.set_max_request_line_bytes(maxRequestLineBytes);
		if (maxHeaderBytes > 0)
			native.set_max_header_bytes(maxHeaderBytes);
		if (maxHeaderCount > 0)
			native.set_max_header_count(maxHeaderCount);
		if (maxBodyBytes != 0)
			native.set_max_body_bytes(maxBodyBytes);
		if (bodyBufferBytes != 0)
			native.set_body_buffer_bytes(bodyBufferBytes);
		if (responseHighWaterBytes != 0)
			native.set_response_high_water_bytes(responseHighWaterBytes);
		if (headerTimeoutMs > 0)
			native.set_header_timeout_ms(headerTimeoutMs);
		if (idleTimeoutMs > 0)
			native.set_idle_timeout_ms(idleTimeoutMs);
		if (bodyTimeoutMs > 0)
			native.set_body_timeout_ms(bodyTimeoutMs);
		if (sseKeepAliveMs > 0)
			native.set_sse_keepalive_ms(sseKeepAliveMs);
		return native;
	}
}
