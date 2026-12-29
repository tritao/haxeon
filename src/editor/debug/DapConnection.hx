package editor.debug;

import haxe.Json;
import haxe.io.Bytes;
import haxe.io.Eof;
import std.thread.Thread;

/** A request of the client, answered once with `DapConnection.respond` or `DapConnection.fail`. */
typedef DapRequest = {
	final seq:Int;
	final command:String;
	final arguments:Dynamic;
}

/**
 * The client's side of the adapter: the Debug Adapter Protocol over standard input and output. A thread reads the requests and
 * the adapter's loop handles them; everything is sent from the loop.
 */
class DapConnection {
	final input = Sys.stdin();
	final output = Sys.stdout();
	var sequence = 0;

	public function new()
		std.io.Stdio.setBinary();

	/** Has `loop` run `handle` for each request, and `ended` once the client closes its end. */
	public function listen(loop:AdapterLoop, @:escaping handle:DapRequest->Void, @:escaping ended:Void->Void):Void {
		Thread.spawn("adapter.client", () -> {
			while (true) {
				var message:Null<String> = try receive() catch (_:Eof) null;
				if (message == null)
					break;
				var request:Dynamic = Json.parse(message);
				if (request.type == "request") {
					var received:DapRequest = {seq: request.seq,
						command: (request.command: Null<String>) ?? "",
						arguments: request.arguments ?? {}
					};
					loop.post(() -> handle(received));
				}
			}
			loop.post(ended);
		});
	}

	public function respond(request:DapRequest, ?body:Dynamic):Void
		send({
			type: "response",
			request_seq: request.seq,
			command: (request.command: Null<String>) ?? "",
			success: true,
			body: body
		});

	public function fail(request:DapRequest, message:String):Void
		send({
			type: "response",
			request_seq: request.seq,
			command: (request.command: Null<String>) ?? "",
			success: false,
			message: message,
			body: {error: {id: 3000, format: message, showUser: true}}
		});

	public function event(name:String, ?body:Dynamic):Void
		send({type: "event", event: name, body: body});

	function send(message:Dynamic):Void {
		var record:Dynamic = withoutNulls(message);
		record.seq = ++sequence;
		var bytes = Bytes.ofString(Json.stringify(record));
		output.writeString('Content-Length: ${bytes.length}\r\n\r\n');
		output.write(bytes);
		output.flush();
	}

	/** The next message's text; throws `Eof` at the end of the input. */
	function receive():String {
		var length = -1;
		while (true) {
			var header = input.readLine();
			if (header.isEmpty()) {
				if (length >= 0)
					return input.readString(length);
				continue;
			}
			var lower = header.toLowerCase();
			if (lower.startsWith("content-length:"))
				length = Std.parseInt(StringTools.trim(lower.removePrefix("content-length:"))) ?? -1;
		}
	}

	/** `value` without its null fields: the protocol leaves an absent field out. */
	static function withoutNulls(value:Dynamic):Dynamic {
		if (Std.isOfType(value, Array))
			return [for (item in (value:Array<Dynamic>)) withoutNulls(item)];
		if (value == null || Std.isOfType(value, String) || !Reflect.isObject(value))
			return value;
		var result:Dynamic = {};
		for (name in Reflect.fields(value)) {
			var field:Dynamic = Reflect.field(value, name);
			if (field != null)
				Reflect.setField(result, name, withoutNulls(field));
		}
		return result;
	}
}
