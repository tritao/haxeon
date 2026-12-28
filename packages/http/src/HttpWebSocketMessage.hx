package haxeon.http;

import std.bytes.Bytes;

/** One whole message of a WebSocket's client, from `HttpWebSocket.receiveAsync`. */
enum HttpWebSocketMessage {
	/** A text message. */
	Text(text:String);

	/** A binary message. */
	Binary(bytes:Bytes);
}
