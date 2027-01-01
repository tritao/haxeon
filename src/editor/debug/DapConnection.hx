package editor.debug;

import compiler.core.DynamicJson;
import runtime.DynamicAccess;
import runtime.NumberText;
import std.bytes.Bytes;
import std.bytes.EndOfBytes;
import std.io.BufferedReader;
import std.io.IoError;
import std.io.Stdio;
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
	final input = new BufferedReader(Stdio.stdin());
	final output = Stdio.stdout();
	var sequence = 0;
	var gone = false;

	public function new()
		Stdio.setBinary();

	/** Has `loop` run `handle` for each request, and `ended` once the client closes its end. */
	public function listen(loop:AdapterLoop, @:escaping handle:DapRequest->Void, @:escaping ended:Void->Void):Void {
		Thread.spawn("adapter.client", () -> {
			while (true) {
				var message:Null<String> = try receive() catch (_:EndOfBytes) null;
				if (message == null)
					break;
				// A message that is no request is skipped: its length framed it, so the next one is whole.
				var received = try parseRequest(message) catch (_:Exception) null;
				if (received != null) {
					final request = received;
					loop.post(() -> handle(request));
				}
			}
			loop.post(ended);
		});
	}

	static function parseRequest(message:String):Null<DapRequest> {
		var request:Dynamic = DynamicJson.parse(message);
		if (request == null || !DynamicAccess.isObject(request) || request.type != "request")
			return null;
		return {seq: request.seq,
			command: (request.command: Null<String>) ?? "",
			arguments: request.arguments ?? {}
		};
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
		var bytes = Bytes.ofString(DynamicJson.stringify(record));
		// A client that is gone takes nothing more: its end of the input, which ends the session, follows.
		if (gone)
			return;
		try {
			check(output.writeText('Content-Length: ${bytes.length}\r\n\r\n'));
			check(output.write(bytes));
			check(output.flush());
		} catch (_:Exception)
			gone = true;
	}

	/** The next message's text; throws `EndOfBytes` at the end of the input. */
	function receive():String {
		var length = -1;
		while (true) {
			var header = readHeader();
			if (header.isEmpty()) {
				if (length >= 0)
					return readBody(length);
				continue;
			}
			var lower = header.toLowerCase();
			if (lower.startsWith("content-length:"))
				length = NumberText.parseIntPrefix(lower.removePrefix("content-length:").trim()) ?? -1;
		}
	}

	function readHeader():String {
		var line = check(input.readLine());
		if (line == null)
			throw new EndOfBytes();
		return line;
	}

	function readBody(length:Int):String {
		var body = Bytes.alloc(length), filled = 0;
		while (filled < length) {
			var count = check(input.read(body, filled, length - filled));
			if (count == 0)
				throw new EndOfBytes();
			filled += count;
		}
		return body.toString();
	}

	static function check<T>(result:Result<T, IoError>):T
		return switch result {
			case Ok(value): value;
			case Err(error): throw new Exception(error.describe());
		}

	/** `value` without its null fields: the protocol leaves an absent field out. */
	static function withoutNulls(value:Dynamic):Dynamic {
		if (value is Array)
			return [for (item in (value:Array<Dynamic>)) withoutNulls(item)];
		if (value == null || (value is String) || !DynamicAccess.isObject(value))
			return value;
		var result:Dynamic = {};
		for (name in DynamicAccess.fields(value)) {
			var field:Dynamic = DynamicAccess.field(value, name);
			if (field != null)
				DynamicAccess.setField(result, name, withoutNulls(field));
		}
		return result;
	}
}
