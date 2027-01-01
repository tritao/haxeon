import std.async.Future;
import std.async.Promise;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;

// A service method that takes a ProgressReporter reports typed events in process, and through ServiceDispatch as JSON-RPC
// notifications. The exit code is the first check that failed, so that it runs where a program cannot print.

struct CutRequest {
	public final panels:Int;
	public final kerf:Float = 0.5;
}

interface Stock {
	function count():Int;

	/**
	 * Cuts panels.
	 * @param progress not an argument
	 */
	@:name("stock.cut") function cut(request:CutRequest, progress:ProgressReporter):Result<Int, String>;
	function export(progress:ProgressReporter, name:String, ?copies:Int):String;
	function sweep(?progress:ProgressReporter):Void;
	function crash(progress:ProgressReporter):Int;
}

class Shop implements Stock {
	public var observed = 0;
	public var kept:Null<ProgressReporter> = null;

	public function new() {}

	public function count():Int
		return 3;

	public function cut(request:CutRequest, progress:ProgressReporter):Result<Int, String> {
		kept = progress;
		if (progress.isObserved())
			observed++;
		progress.report(0, request.panels, "nesting");
		for (panel in 0...request.panels) {
			if (panel == 3)
				return Err("blade");
			progress.step('panel $panel');
		}
		return Ok(request.panels);
	}

	public function export(progress:ProgressReporter, name:String, ?copies:Int):String {
		progress.step();
		progress.step("writing");
		return '$name x${copies ?? 1}';
	}

	public function sweep(?progress:ProgressReporter):Void
		progress?.report(1, 4);

	public function crash(progress:ProgressReporter):Int {
		kept = progress;
		progress.report(1, 2);
		throw Exception("jammed");
	}
}

interface Simulation {
	function now(progress:ProgressReporter):Int;
	@:name("sim.run") function run(steps:Int, progress:ProgressReporter):Future<Result<Int, String>>;
	function wait(progress:ProgressReporter):Future<Int>;
	function crash(progress:ProgressReporter):Future<Int>;
}

class Simulator implements Simulation {
	public var running = Promise<Result<Int, String>>();
	public var reporter = ProgressReporter();
	public var cancelled = 0;

	public function new() {}

	public function now(progress:ProgressReporter):Int {
		progress.step("now");
		return 7;
	}

	public function run(steps:Int, progress:ProgressReporter):Future<Result<Int, String>> {
		reporter = progress;
		running = Promise<Result<Int, String>>();
		final promise = running;
		promise.setControls(() -> {
			cancelled++;
			progress.step("stopping");
			promise.cancel();
		});
		progress.report(0, steps);
		return promise.future;
	}

	public async function wait(progress:ProgressReporter):Future<Int> {
		progress.step("waiting");
		final done = await running.future;
		progress.step("waited");
		return done.unwrapOr(-1);
	}

	public function crash(progress:ProgressReporter):Future<Int> {
		reporter = progress;
		progress.step();
		throw Exception("diverged");
	}
}

var failed = 0;

function expect(check:Int, passed:Bool):Void
	if (!passed && failed == 0)
		failed = check;

function shown(event:ProgressEvent):String
	return '${event.current}/${event.total ?? -1.0}${event.message == null ? "" : " " + event.message}';

function messageOf(work:() -> Void):String
	return try {
		work();
		"none";
	} catch (error:Exception) error.message;

/** A JSON-RPC server over both tables, as an adapter for MCP writes it: what it sends, in order. */
class Server {
	public final sent:Array<String> = [];
	final methods:Array<AsyncServiceMethodInfo>;

	public function new(methods:Array<AsyncServiceMethodInfo>)
		this.methods = methods;

	function send(id:JsonValue, name:String, value:JsonValue):Void
		sent.push(JsonValue.Object(JsonObject.of([
			JsonField("jsonrpc", Text("2.0")),
			JsonField("id", id),
			JsonField(name, value)
		])).toString());

	public function receive(text:String):Void {
		final request = Json.parse(text).unwrap();
		final id = request.field("id") ?? JsonValue.Null;
		final params = request.field("params");
		final name = params?.field("name")?.asText();
		final method = methods.find(entry -> entry.name == name) ?? throw Exception("no such method");
		try {
			method.invokeWithProgress(params?.field("arguments") ?? JsonValue.Null,
				ServiceDispatch.progressNotifications(params, message -> {
					sent.push(message.toString());
				})).onComplete(outcome -> switch outcome {
				case Success(Ok(value)): send(id, "result", value);
				case Success(Err(error)): send(id, "error", Text(error.describe()));
				case Failed(error): send(id, "error", Text(error.message));
				case Cancelled, Stopped: send(id, "error", Text("cancelled"));
			});
		} catch (error:Exception) {
			send(id, "error", Text(error.message));
		}
	}
}

function note(token:String, rest:String):String
	return '{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":$token,$rest}}';

function checkSync():Void {
	final shop = Shop(), events:Array<String> = [];
	final listen = (event:ProgressEvent) -> {
		events.push(shown(event));
	};

	// In process: typed values, no JSON.
	expect(1, shop.cut(CutRequest(2), ProgressReporter(listen)).unwrap() == 2);
	expect(2, events.join(",") == "0/2 nesting,1/2 panel 0,2/2 panel 1");
	expect(3, shop.cut(CutRequest(1), ProgressReporter()).unwrap() == 1 && shop.observed == 1);
	shop.sweep();
	expect(4, ProgressEvent(1, 4, null).fraction() == 0.25 && ProgressEvent(5, 4, null).fraction() == 1.0
		&& ProgressEvent(1, null, null).fraction() == null && ProgressEvent(1, 0, null).fraction() == null);

	final methods = ServiceDispatch.of<Stock>(shop);
	function method(name:String):ServiceMethodInfo
		return methods.find(entry -> entry.name == name) ?? throw Exception("no such method");
	final cut = method("stock.cut");

	// The reporter is no argument: a record beside it is still the whole input.
	expect(10, cut.inputSchema.toString()
		== '{"type":"object","properties":{"panels":{"type":"integer"},"kerf":{"type":"number","default":0.5}},"required":["panels"],"additionalProperties":false,"title":"CutRequest"}');
	expect(11,
		method("sweep").inputSchema.toString() == '{"type":"object","properties":{},"additionalProperties":false}');
	expect(12, method("export").inputSchema.field("properties")?.asObject()?.has("progress") == false);
	expect(13, method("sweep").invokeJson(Json.parse('{"progress":1}').unwrap())
		.match(Err(InvalidArgs('Unknown argument "progress"'))));

	// `invokeJson` is as it was, and reports to no one.
	events.truncate(0);
	expect(20, method("count").invokeJson(Json.parse("{}").unwrap()).unwrap().toString() == "3");
	expect(21, cut.invokeJson(Json.parse('{"panels":2}').unwrap()).unwrap().toString() == "2" && shop.observed == 1);
	expect(22, method("count").invokeWithProgress(Json.parse("{}").unwrap(), listen).unwrap().toString() == "3");
	expect(23, events.length == 0);

	expect(30, cut.invokeWithProgress(Json.parse('{"panels":1}').unwrap(), listen).unwrap().toString() == "1");
	expect(31, events.join(",") == "0/1 nesting,1/1 panel 0" && shop.observed == 2);
	shop.kept?.step("late");
	expect(32, events.length == 2 && shop.kept?.isObserved() == false);
	events.truncate(0);
	expect(33, method("export").invokeWithProgress(Json.parse('{"name":"a","copies":2}').unwrap(), listen).unwrap()
		.toString() == '"a x2"' && events.join(",") == "1/-1,2/-1 writing");
	events.truncate(0);
	method("sweep").invokeWithProgress(Json.parse("{}").unwrap(), listen).unwrap();
	expect(34, events.join(",") == "1/4");

	// Refused arguments, an error returned, one thrown, and one the listener throws.
	events.truncate(0);
	expect(40, cut.invokeWithProgress(Json.parse("{}").unwrap(), listen)
		.match(Err(InvalidArgs('Missing required argument "panels"'))) && events.length == 0);
	expect(41, cut.invokeWithProgress(Json.parse('{"panels":9}').unwrap(), listen).match(Err(HandlerError("blade", _)))
		&& events.length == 4);
	events.truncate(0);
	expect(42, messageOf(() -> {
		_ = method("crash").invokeWithProgress(Json.parse("{}").unwrap(), listen);
	}) == "jammed" && events.join(",") == "1/2" && shop.kept?.isObserved() == false);
	expect(43, messageOf(() -> {
		_ = cut.invokeWithProgress(Json.parse('{"panels":1}').unwrap(), _ -> throw Exception("closed"));
	}) == "closed" && shop.kept?.isObserved() == false);
}

function checkAsync():Void {
	final simulator = Simulator(), events:Array<String> = [];
	final listen = (event:ProgressEvent) -> {
		events.push(shown(event));
	};
	final methods = ServiceDispatch.ofAsync<Simulation>(simulator);
	function call(name:String, input:String):Future<Result<JsonValue, DispatchError>>
		return (methods.find(entry -> entry.name == name) ?? throw Exception("no such method"))
			.invokeWithProgress(Json.parse(input).unwrap(), listen);

	expect(50, call("now", "{}").outcome.match(Success(Ok(_))) && events.join(",") == "1/-1 now");
	events.truncate(0);

	final run = call("sim.run", '{"steps":2}');
	simulator.reporter.step("first");
	expect(51, !run.isComplete() && events.join(",") == "0/2,1/2 first");
	run.onComplete(_ -> {
		// The caller has the answer: nothing more is reported.
		simulator.reporter.step("late");
	});
	simulator.running.complete(Ok(5));
	expect(52, run.outcome.match(Success(Ok(Integer(5)))) && events.length == 2);
	events.truncate(0);

	final refused = call("sim.run", '{"steps":1}');
	simulator.running.complete(Err("unstable"));
	expect(53, refused.outcome.match(Success(Err(HandlerError("unstable", _)))) && !simulator.reporter.isObserved());
	events.truncate(0);

	// What the method reports while it stops still arrives; nothing after it has.
	final dropped = call("sim.run", '{"steps":1}');
	expect(54, dropped.cancel() && simulator.cancelled == 1 && dropped.outcome.match(Cancelled));
	simulator.reporter.step("late");
	expect(55, events.join(",") == "0/1,1/1 stopping");
	final ignored = call("sim.run", '{"steps":1}');
	ignored.stopObserving();
	expect(56, !simulator.reporter.isObserved());
	events.truncate(0);

	simulator.running = Promise<Result<Int, String>>();
	final waiting = call("wait", "{}");
	expect(57, events.join(",") == "1/-1 waiting");
	simulator.running.complete(Ok(4));
	expect(58, waiting.outcome.match(Success(Ok(Integer(4)))) && events.join(",") == "1/-1 waiting,2/-1 waited");
	expect(59, messageOf(() -> {
		call("crash", "{}");
	}) == "diverged" && !simulator.reporter.isObserved());
}

function checkWire():Void {
	final simulator = Simulator(), stock = Server(ServiceDispatch.ofAsync<Stock>(Shop()));
	stock.receive('{"id":1,"params":{"name":"stock.cut","arguments":{"panels":1},"_meta":{"progressToken":"t"}}}');
	expect(70, stock.sent.join("\n") == [
		note('"t"', '"progress":0,"total":1,"message":"nesting"'),
		note('"t"', '"progress":1,"total":1,"message":"panel 0"'),
		'{"jsonrpc":"2.0","id":1,"result":1}'
	].join("\n"));
	stock.sent.truncate(0);
	// Without a token, or with one that is neither a string nor an integer, only the answer is sent.
	stock.receive('{"id":2,"params":{"name":"stock.cut","arguments":{"panels":1}}}');
	stock.receive('{"id":3,"params":{"name":"stock.cut","arguments":{"panels":1},"_meta":{"progressToken":null}}}');
	expect(71, stock.sent.join("\n") == '{"jsonrpc":"2.0","id":2,"result":1}\n{"jsonrpc":"2.0","id":3,"result":1}');
	stock.sent.truncate(0);
	stock.receive('{"id":4,"params":{"name":"crash","arguments":{},"_meta":{"progressToken":9}}}');
	expect(72,
		stock.sent.join("\n") == note("9", '"progress":1,"total":2') + '\n{"jsonrpc":"2.0","id":4,"error":"jammed"}');

	final sim = Server(ServiceDispatch.ofAsync<Simulation>(simulator));
	sim.receive('{"id":5,"params":{"name":"sim.run","arguments":{"steps":2},"_meta":{"progressToken":5}}}');
	simulator.reporter.step();
	expect(73, sim.sent.length == 2);
	simulator.running.complete(Err("unstable"));
	simulator.reporter.step();
	expect(74, sim.sent.join("\n") == [
		note("5", '"progress":0,"total":2'),
		note("5", '"progress":1,"total":2'),
		'{"jsonrpc":"2.0","id":5,"error":"unstable"}'
	].join("\n"));

	// MCP takes only values that increase, and JSON only finite ones.
	final frames:Array<String> = [];
	final reporter =
		ProgressReporter(ServiceDispatch.progressNotifications(Json.parse('{"_meta":{"progressToken":1}}').unwrap(),
		message -> {
			frames.push(message.toString());
		}));
	reporter.report(0.5, 1);
	reporter.report(0.5, 1, "again");
	reporter.report(0.25, 1);
	reporter.report(Math.NaN);
	reporter.report(Math.POSITIVE_INFINITY);
	reporter.report(0.75, Math.POSITIVE_INFINITY);
	expect(75, frames.join("\n") == note("1", '"progress":0.5,"total":1') + "\n" + note("1", '"progress":0.75'));
}

function main():Int {
	checkSync();
	checkAsync();
	checkWire();
	return failed == 0 ? 42 : failed;
}
