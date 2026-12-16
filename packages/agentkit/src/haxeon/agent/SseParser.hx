package haxeon.agent;

import std.bytes.Bytes;
import std.bytes.BytesBuffer;

/** Incremental Server-Sent Events decoder. Chunks may split lines, multi-byte characters and events. */
internal class SseParser {
	final onEvent:(name:String, data:String) -> Void;
	var pending:BytesBuffer = new BytesBuffer();
	var pendingLength = 0;
	var eventName = "";
	var dataLines:Array<String> = [];
	var started = false;

	public function new(@:escaping onEvent:(name:String, data:String) -> Void)
		this.onEvent = onEvent;

	public function feed(chunk:Bytes):Void {
		var start = 0;
		var length = chunk.length;
		for (index in 0...length) {
			if (chunk.get(index) == 10) {
				if (pendingLength == 0) {
					var sliceLength = index - start;
					if (sliceLength > 0 && chunk.get(index - 1) == 13)
						sliceLength--;
					line(sliceLength == 0 ? "" : chunk.getString(start, sliceLength));
				} else {
					if (index > start) {
						pending.addBytes(chunk, start, index - start);
						pendingLength += index - start;
					}
					line(takeLine());
				}
				start = index + 1;
			}
		}
		if (start < length) {
			pending.addBytes(chunk, start, length - start);
			pendingLength += length - start;
		}
	}

	/** Flushes a final event the server did not terminate with a blank line. */
	public function finish():Void {
		if (pendingLength > 0)
			line(takeLine());
		dispatch();
	}

	function takeLine():String {
		var bytes = pending.getBytes();
		pending = new BytesBuffer();
		pendingLength = 0;
		var length = bytes.length;
		if (length > 0 && bytes.get(length - 1) == 13)
			length--;
		return length == 0 ? "" : bytes.getString(0, length);
	}

	function line(text:String):Void {
		if (text == "") {
			dispatch();
			return;
		}
		if (text.charAt(0) == ":")
			return;
		var colon = text.indexOf(":");
		var field = colon < 0 ? text : text.substr(0, colon);
		var value = colon < 0 ? "" : text.substr(colon + 1);
		if (value.charAt(0) == " ")
			value = value.substr(1);
		switch field {
			case "event":
				eventName = value;
				started = true;
			case "data":
				dataLines.push(value);
				started = true;
			default:
		}
	}

	function dispatch():Void {
		if (!started)
			return;
		var name = eventName == "" ? "message" : eventName;
		var data = dataLines.join("\n");
		eventName = "";
		dataLines = [];
		started = false;
		onEvent(name, data);
	}
}
