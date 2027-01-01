import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.collections.ReadonlyArray;
import std.json.Json;
import std.json.JsonValue;
import std.rpc.ServiceDispatch;

// ServiceDispatch.ofAsync takes methods that answer at once beside ones that return a Future. The exit code is the first check
// that failed, so that it runs where a program cannot print.

struct Nothing {}

@:wire(string) enum Refusal {
	Closed;
	@:name("too_far") TooFar;
}

struct Fault {
	public final code:Int;
	public final reason:Refusal;
}

class Opaque {
	public final act:() -> Void;

	public function new() {
		act = () -> {};
	}

	public function toString():String
		return "opaque";
}

abstract Metres(Float) from Float to Float {}

typedef Later<T> = Future<Result<T, Fault>>;

interface Shop {
	function now(amount:Int):Int;
	function check(amount:Int):Result<Int, Refusal>;
	function reset():Void;

	/**
	 * Sells some.
	 * @param amount how many
	 */
	@:name("shop.sell") function sell(@:min(1) @:max(9) amount:Int):Later<String>;
	function total():Future<Int>;
	function close():Future<Void>;
	function clean():Future<Result<Void, String>>;
	function odd():Future<Result<Int, Opaque>>;
	function ping(nothing:Nothing):Future<Nothing>;
	function mend(fault:Fault, times:Int = 3):Future<Int>;
	function stock(counts:Map<String, Int>):Future<Int>;
	function measure(lengths:ReadonlyArray<Metres>, extra:Metres = 2.5):Later<ReadonlyArray<Metres>>;
}

class Counter implements Shop {
	public var calls = 0;
	public var cancelled = 0;
	public var selling = Promise<Result<String, Fault>>();
	public var totalling = Promise<Int>();
	public var closing = Promise<Void>();
	public var cleaning = Promise<Result<Void, String>>();

	public function new() {}

	public function now(amount:Int):Int {
		calls++;
		return amount * 2;
	}

	public function check(amount:Int):Result<Int, Refusal>
		return amount > 3 ? Err(TooFar) : Ok(amount);

	public function reset():Void
		calls = 0;

	public function sell(amount:Int):Later<String> {
		calls++;
		selling = Promise<Result<String, Fault>>();
		final promise = selling;
		promise.setControls(() -> {
			cancelled++;
			promise.cancel();
		});
		return promise.future;
	}

	public function total():Future<Int>
		return totalling.future;

	public function close():Future<Void>
		return closing.future;

	public function clean():Future<Result<Void, String>>
		return cleaning.future;

	public function odd():Future<Result<Int, Opaque>>
		return Future.resolved((Err(Opaque()):Result<Int, Opaque>));

	public function ping(nothing:Nothing):Future<Nothing>
		return Future.resolved(nothing);

	public function mend(fault:Fault, times:Int = 3):Future<Int> {
		calls++;
		return Future.resolved(fault.code * times);
	}

	public function stock(counts:Map<String, Int>):Future<Int>
		return Future.resolved([for (name in counts.keys()) name].length);

	public function measure(lengths:ReadonlyArray<Metres>, extra:Metres = 2.5):Later<ReadonlyArray<Metres>> {
		final longer:ReadonlyArray<Metres> = [for (length in lengths)((length:Float) + (extra:Float):Metres)];
		return Future.resolved((Ok(longer):Result<ReadonlyArray<Metres>, Fault>));
	}
}

var failed = 0;

function expect(check:Int, passed:Bool):Void
	if (!passed && failed == 0)
		failed = check;

/** What `answer` settled with, as text: `pending` before it has. */
function shown(answer:Future<Result<JsonValue, DispatchError>>):String
	return switch answer.outcome {
		case null: "pending";
		case Success(Ok(value)): value.toString();
		case Success(Err(InvalidArgs(message))): 'invalid: $message';
		case Success(Err(HandlerError(message, data))): 'failed: $message ${data == null ? "-" : data.toString()}';
		case Failed(error): 'threw: ${error.message}';
		case Cancelled: "cancelled";
		case Stopped: "stopped";
	}

function main():Int {
	final shop = Counter();
	final methods = ServiceDispatch.ofAsync<Shop>(shop);
	function method(name:String):AsyncServiceMethodInfo
		return methods.find(entry -> entry.name == name) ?? throw Exception("no such method");
	function call(name:String, input:String):Future<Result<JsonValue, DispatchError>>
		return method(name).invokeJson(Json.parse(input).unwrap());

	// Methods that answer at once.
	expect(1, shown(call("now", '{"amount":4}')) == "8");
	expect(2, shown(call("check", '{"amount":4}')) == 'failed: TooFar "too_far"');
	expect(3, shown(call("check", '{"amount":2}')) == "2");
	expect(4, shown(call("reset", "{}")) == "null" && shop.calls == 0);
	expect(5, !call("now", '{"amount":4}').cancel());
	shop.calls = 0;

	// Schemas are of what the future settles with.
	final sell = method("shop.sell");
	expect(10, sell.doc == "Sells some.");
	expect(11, sell.inputSchema.toString()
		== '{"type":"object","properties":{"amount":{"type":"integer","minimum":1,"maximum":9,"description":"how many"}},"required":["amount"],"additionalProperties":false}');
	expect(12, sell.outputSchema.toString() == '{"type":"string"}');
	expect(13, sell.errorSchema?.toString()
		== '{"type":"object","properties":{"code":{"type":"integer"},"reason":{"type":"string","enum":["Closed","too_far"],"title":"Refusal"}},"required":["code","reason"],"additionalProperties":false,"title":"Fault"}');
	expect(14, method("total").outputSchema.toString() == '{"type":"integer"}' && method("total").errorSchema == null);
	expect(15, method("close").outputSchema.toString() == '{"type":"null"}');
	expect(16, method("clean").errorSchema?.toString() == '{"type":"string"}');
	expect(17, method("odd").errorSchema == null);

	// Refused arguments settle at once, without a call.
	expect(20, shown(call("shop.sell", "{}")) == 'invalid: Missing required argument "amount"');
	expect(21, shown(call("shop.sell", '{"amount":0}')) == 'invalid: Invalid argument "amount": must be at least 1');
	expect(22,
		shown(call("shop.sell", '{"amount":"x"}')) == 'invalid: Invalid argument "amount": Expected JSON integer');
	expect(23, shown(call("shop.sell", '{"amount":2,"amuont":3}')) == 'invalid: Unknown argument "amuont"');
	expect(24, shown(call("mend", '{"fault":{"code":2,"reason":"Closed","why":"x"}}'))
		== 'invalid: Unknown argument "fault.why"');
	expect(25, shop.calls == 0);
	expect(26, shown(call("mend", '{"fault":{"code":2,"reason":"Closed"}}')) == "6");
	expect(27, shown(call("stock", '{"counts":{"any":1,"key":2}}')) == "2");
	expect(28, method("mend").inputSchema.field("properties")?.field("times")?.toString()
		== '{"anyOf":[{"type":"integer"},{"type":"null"}],"default":3}');
	expect(29, shown(call("measure", '{"lengths":[1,2.5]}')) == "[3.5,5]"
		&& shown(call("measure", '{"lengths":[1],"extra":0.25}')) == "[1.25]"
		&& shown(call("measure", '{"lengths":null}')) == 'invalid: Invalid argument "lengths": Expected JSON array');
	shop.calls = 0;

	final sold = call("shop.sell", '{"amount":2}');
	expect(30, shop.calls == 1 && shown(sold) == "pending" && sold.canCancel());
	shop.selling.complete(Ok("done"));
	expect(31, shown(sold) == '"done"');
	final refused = call("shop.sell", '{"amount":2}');
	shop.selling.complete(Err(Fault(7, Closed)));
	expect(32, shown(refused).endsWith(' {"code":7,"reason":"Closed"}'));

	final dropped = call("shop.sell", '{"amount":2}');
	expect(40, dropped.cancel() && shop.cancelled == 1 && shown(dropped) == "cancelled");
	final stopped = call("shop.sell", '{"amount":2}');
	shop.selling.future.stopObserving();
	expect(41, shown(stopped) == "stopped");

	final total = call("total", "{}");
	expect(50, !total.canCancel() && shown(total) == "pending");
	shop.totalling.complete(12);
	expect(51, shown(total) == "12" && shown(call("total", "{}")) == "12");

	final closed = call("close", "{}");
	expect(60, shown(closed) == "pending");
	shop.closing.resolve(Success());
	expect(61, shown(closed) == "null");
	shop.closing = Promise<Void>();
	final unclosed = call("close", "{}");
	shop.closing.cancel();
	expect(62, shown(unclosed) == "cancelled");

	final cleaned = call("clean", "{}");
	shop.cleaning.complete(Err("stuck"));
	expect(70, shown(cleaned) == 'failed: stuck "stuck"');
	shop.cleaning = Promise<Result<Void, String>>();
	final cleaner = call("clean", "{}");
	shop.cleaning.complete(Ok());
	expect(71, shown(cleaner) == "null");
	expect(72, shown(call("odd", "{}")) == "failed: opaque -");
	expect(73, shown(call("ping", "{}")) == "{}");
	return failed == 0 ? 42 : failed;
}
