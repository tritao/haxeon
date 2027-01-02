package haxeon.http;

import nativekit.ffi.NativeKitNetTypes.HttpServerWsOptions;

/** How `HttpServerRequest.upgradeWebSocket` answers a client. Zero leaves each limit at NativeKit's default. */
class HttpWebSocketOptions {
	/** The subprotocol to select: one of those in the request's `Sec-WebSocket-Protocol` header, or null for none. */
	public var protocol:Null<String> = null;

	/** Further headers of the `101` response, such as `Set-Cookie`. Those the handshake decides are left out. */
	public var headers:Array<HttpHeader> = [];

	/** The largest message accepted, over all its fragments (`0` is 1 MiB). A larger one closes the connection with `1009`. */
	public var maxMessageBytes:Int64 = 0;

	/** Bytes still to be sent at which sending waits for the client to read (`0` uses the server's `responseHighWaterBytes`). */
	public var writeHighWaterBytes:Int64 = 0;

	/** Received bytes waiting for `EventPump.poll` at which the client is no longer read (`0` is 256 KiB). */
	public var receiveHighWaterBytes:Int64 = 0;

	/**
	 * Sends a Ping to a client that has been silent for this many milliseconds, and closes the connection when it stays
	 * silent for as long again. `0` disables both: a client that vanished from the network is then found only by sending.
	 */
	public var pingIntervalMs:Int = 0;

	/** Creates options that select `protocol`, with every limit at its default. */
	public function new(?protocol:String)
		this.protocol = protocol;

	internal function nativeValue():HttpServerWsOptions {
		var native = HttpServerWsOptions();
		if (protocol != null && !protocol.isEmpty())
			native.set_protocol(protocol);
		if (headers.length > 0)
			native.set_headers_packed(HttpServerRequest.encodeHeaders(headers));
		if (maxMessageBytes > 0)
			native.set_max_message_bytes(maxMessageBytes);
		if (writeHighWaterBytes > 0)
			native.set_write_high_water_bytes(writeHighWaterBytes);
		if (receiveHighWaterBytes > 0)
			native.set_receive_high_water_bytes(receiveHighWaterBytes);
		if (pingIntervalMs > 0)
			native.set_ping_interval_ms(pingIntervalMs);
		return native;
	}
}
