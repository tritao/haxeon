// A program over the packages' native libraries, for test-gc-young-natives.sh: an HTTP server and its clients share an event
// pump, whose events, headers and bodies come from NativeKit, while the program keeps some of what it was given across
// collections. `cells` is a package whose own native stores a HashLink value (a .hdll).
import cells.Cells;
import haxeon.http.HttpClient;
import haxeon.http.HttpRequest;
import haxeon.http.HttpServer;
import haxeon.http.HttpServerRequest;
import haxeon.platform.app.Runtime;
import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKitNetTypes.HttpMethod;
import std.bytes.Bytes;
import std.json.Json;

struct Answer {
	public final path:String;
	public final name:String;
	public final body:String;
	public final numbers:Array<Int>;
}

class Main {
	/** Requests answered some rounds ago: their headers are decoded when read, from a copy of the native table. */
	static var kept:Array<HttpServerRequest> = [];
	/** Every answer of the last rounds, old blocks by the time the next is stored beside them. */
	static var answers:Map<Int, Answer> = [];

	/** The texts of the last rounds, stored by a native of `cells`. */
	static final texts:Array<Dynamic> = [for (_ in 0...64) ""];

	static function serve(request:HttpServerRequest):Void {
		kept.push(request);
		if (kept.length > 40) {
			var old = kept.shift();
			if (old != null && old.headerValue("X-Round") == null)
				throw new Exception('the request ${old.path} lost its header');
		}
		final numbers = [for (number in 0...50) number * 7];
		_ = request.respondText(200, Json.encode(new Answer(request.path, request.queryValue("name") ?? "",
			request.headerValue("X-Round") ?? "", numbers)), "application/json");
	}

	static function check(round:Int, text:String):Void {
		final answer:Answer = switch Json.decode<Answer>(text) {
			case Ok(value): value;
			case Err(error): throw new Exception('round $round answered "$text": $error');
		}
		if (answer.path != "/answer" || answer.name != 'round $round' || answer.body != '$round'
			|| answer.numbers[49] != 49 * 7)
			throw new Exception('round $round answered "$text"');
		answers.set(round % 64, answer);
		final before:Dynamic = texts[(round + 1) % 64];
		if (round >= 64 && before != 'text ${round - 63}')
			throw new Exception('round ${round - 63} left "$before"');
		Cells.put(texts, round % 64, 'text $round');
	}

	static function run(events:EventPump, server:HttpServer, client:HttpClient, rounds:Int):Void {
		server.onRequest(serve);
		for (round in 0...rounds) {
			final request = new HttpRequest(HttpMethod.Get, 'http://127.0.0.1:${server.port}/answer?name=round+$round')
				.header("X-Round", '$round');
			request.timeoutSeconds = 10;
			var text:Null<String> = null, failure:Null<String> = null;
			final exchange = client.send(request);
			exchange.complete.onComplete(outcome -> switch outcome {
				case Success(Ok(response)): text = response.body.toString();
				case other: failure = '$other';
			});
			while (text == null && failure == null) {
				events.wait(0.01);
				while (events.poll()) {}
			}
			check(round, text ?? throw new Exception('round $round failed: $failure'));
		}
	}

	static function main():Void {
		scoped var runtime = Runtime.start();
		final server = switch HttpServer.start(runtime.events) {
			case Ok(started): started;
			case Err(error): throw new Exception(error.describe());
		}
		defer server.dispose();
		final client = switch HttpClient.create(runtime.events, true) {
			case Ok(created): created;
			case Err(error): throw new Exception(error.describe());
		}
		defer client.dispose();
		run(runtime.events, server, client, 1500);
		println('packages checked ${answers.size()}');
	}
}
