package editor.debug;

import compiler.core.JsonText;
import compiler.core.JsonValues;
import editor.debug.DapProtocol.DapArguments;
import runtime.NumberText;
import std.bytes.Bytes;
import std.bytes.EndOfBytes;
import std.io.BufferedReader;
import std.io.IoError;
import std.io.Stdio;
import std.json.JsonObject;
import std.json.JsonValue;
import std.thread.Thread;

/** A request of the client, answered once with `DapConnection.respond` or `DapConnection.fail`. */
typedef DapRequest = {
	final seq:Int;
	final command:String;
	/** The request's `arguments`; none when it has none, or one that is no object. */
	final arguments:JsonObject;

	/** Why the request cannot be carried out as sent, which it is then answered with; null for one that was read whole. */
	final unreadable:Null<String>;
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
				var message:Null<Bytes> = try receive() catch (_:EndOfBytes) null;
				if (message == null)
					break;
				// A message that is no request is skipped: its length framed it, so the next one is whole.
				var received = readRequest(message);
				if (received != null) {
					final request = received;
					loop.post(() -> {
						var why = request.unreadable;
						if (why == null) handle(request) else fail(request, why);
					});
				}
			}
			loop.post(ended);
		});
	}

	/**
	 * The request `message` holds, or null when it holds none. One with text no string can hold, a NUL or half a surrogate pair,
	 * is read with those replaced, to be answered as a failure rather than left without an answer.
	 */
	static function readRequest(message:Bytes):Null<DapRequest> {
		try
			return parseRequest(message.toString(), null)
		catch (error:Exception) {
			var why = "The request cannot be read: " + error.message;
			return try parseRequest(readable(message).toString(), why) catch (_:Exception) null;
		}
	}

	/** `message` with what no string can hold replaced, in place: NUL bytes, and the escapes of NULs and surrogates. */
	static function readable(message:Bytes):Bytes {
		var at = 0;
		while (at < message.length) {
			var code = message.get(at);
			if (code == 0)
				message.set(at, " ".code);
			if (code != "\\".code) {
				at++;
				continue;
			}
			if (at + 5 < message.length && message.get(at + 1) == "u".code) {
				var digits = message.sub(at + 2, 4).toString().toLowerCase();
				// A surrogate pair is one character, which is lost with the halves: the request fails either way.
				if (digits == "0000" || digits >= "d800" && digits <= "dfff")
					for (index in 0...4)
						message.set(at + 2 + index, (index == 3 ? "d".code : "f".code));
			}
			at += 2;
		}
		return message;
	}

	static function parseRequest(message:String, unreadable:Null<String>):Null<DapRequest> {
		var request = JsonValues.table(JsonValues.parse(message));
		if (request == null || request.string("type") != "request")
			return null;
		var command = JsonValues.get(request, "command");
		var arguments = JsonValues.table(JsonValues.get(request, "arguments"));
		return {
			seq: new DapArguments(request).int("seq"),
			command: command == null ? "" : command.asText() ?? throw new Exception("The command is not a string"),
			arguments: arguments ?? JsonObject.of([]),
			unreadable: unreadable
		};
	}

	public function respond(request:DapRequest, ?body:JsonRecord):Void
		send(new JsonRecord().text("type", "response")
			.int("request_seq", request.seq)
			.text("command", request.command)
			.bool("success", true)
			.record("body", body));

	public function fail(request:DapRequest, message:String):Void
		send(new JsonRecord().text("type", "response")
			.int("request_seq", request.seq)
			.text("command", request.command)
			.bool("success", false)
			.text("message", message)
			.record("body", new JsonRecord().record("error",
			new JsonRecord().int("id", 3000).text("format", message).bool("showUser", true))));

	public function event(name:String, ?body:JsonRecord):Void
		send(new JsonRecord().text("type", "event").text("event", name).record("body", body));

	function send(message:JsonRecord):Void {
		var writer = JsonText.writer();
		JsonText.write(writer, message.int("seq", ++sequence).value());
		var bytes = Bytes.ofString(writer.toString());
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

	/** The next message's body; throws `EndOfBytes` at the end of the input. */
	function receive():Bytes {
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

	function readBody(length:Int):Bytes {
		var body = Bytes.alloc(length), filled = 0;
		while (filled < length) {
			var count = check(input.read(body, filled, length - filled));
			if (count == 0)
				throw new EndOfBytes();
			filled += count;
		}
		return body;
	}

	static function check<T>(result:Result<T, IoError>):T
		return switch result {
			case Ok(value): value;
			case Err(error): throw new Exception(error.describe());
		}
}
