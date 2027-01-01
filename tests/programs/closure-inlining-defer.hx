// What a program means does not change when a closure made in a body is inlined into the carrier that calls it (ADR 0028):
// a carrier's `defer` runs however its lambda ends, in the same order, and what the lambda writes the caller sees. Every build
// runs this, with IR inlining and without; `ClosureInliningMain` counts what it allocates.
class Context {
	public var style:Int = 0;
	public var log:Array<String> = [];

	public function new() {}

	public function withStyle<T>(next:Int, build:Void->T):T {
		var previous = style;
		style = next;
		defer style = previous;
		return build();
	}

	public function traced<T>(name:String, build:Void->T):T {
		log.push("enter " + name);
		defer log.push("leave " + name);
		return build();
	}

	public function twice(build:Int->Int):Int {
		defer style += 1000;
		return build(1) + build(2);
	}
}

class Holder {
	public var value:Int = 5;
	public var kept:Null<Void->Int>;

	public function new() {}

	public function keep(@:escaping build:Void->Int):Int {
		kept = build;
		return build();
	}
}

function fail(message:String):Int {
	throw message;
}

@:noInline function notInlined(x:Int):Int
	return x + 1;

function plain(context:Context, k:Int):Int
	return context.withStyle(3, () -> context.style + k);

function throwing(context:Context, k:Int):Int
	return context.withStyle(4, () -> {
		if (k > 10)
			throw "big " + context.style;
		return context.style + k;
	});

function nested(context:Context, k:Int):Int
	return context.traced("outer", () -> context.withStyle(1, () -> context.traced("inner", () -> {
		if (k < 0)
			return fail("negative at " + context.style);
		return context.style * 10 + k;
	})));

function catching(context:Context, k:Int):String {
	try {
		return "" + nested(context, k);
	} catch (error:std.Exception) {
		return error.message;
	}
}

function callerDefers(context:Context, k:Int):Int {
	var seen = 0;
	{
		defer context.log.push("caller " + context.style);
		seen = context.withStyle(7, () -> context.style + k);
	}
	return seen;
}

@:nullSafety(Off)
function missing(context:Context, other:Holder):Int
	return context.withStyle(9, () -> other.value);

function results(k:Int):Int {
	var start:Result<Int, String> = Ok(k);
	return start.map(v -> v + k)
		.andThen(v -> v > 0 ? Ok(v * 2) : Err("not positive " + k))
		.mapErr(message -> message + " / " + k)
		.unwrapOr(-k);
}

function written(context:Context):Int {
	var sum = 0;
	for (i in 0...4)
		sum = context.withStyle(i, () -> {
			sum += context.style;
			return sum;
		});
	return sum;
}

function main():Int {
	var context = new Context();
	context.style = 2;
	if (plain(context, 1) != 4 || context.style != 2)
		return 1;
	if (throwing(context, 1) != 5 || context.style != 2)
		return 2;
	var caught = "";
	try {
		throwing(context, 11);
	} catch (error:std.Exception) {
		caught = error.message;
	}
	if (caught != "big 4" || context.style != 2)
		return 3;
	if (catching(context, 3) != "13" || context.log.join(",") != "enter outer,enter inner,leave inner,leave outer")
		return 4;
	context.log = [];
	if (catching(context, -1) != "negative at 1" || context.style != 2
		|| context.log.join(",") != "enter outer,enter inner,leave inner,leave outer")
		return 5;
	context.log = [];
	if (callerDefers(context, 1) != 8 || context.log.join(",") != "caller 2")
		return 6;
	// The lambda throws on a null receiver: the carrier's `defer` still restores.
	var failed = false;
	@:nullSafety(Off) var nothing:Holder = null;
	try {
		missing(context, nothing);
	} catch (_:std.Exception) {
		failed = true;
	}
	if (!failed || context.style != 2 || missing(context, new Holder()) != 5)
		return 7;
	if (results(3) != 12 || results(-2) != 2)
		return 8;
	if (written(context) != 6 || context.style != 2)
		return 9;
	var offset = 10;
	if (context.twice(v -> v + offset) != 23 || context.style != 1002)
		return 10;
	var holder = new Holder();
	if (holder.keep(() -> offset + 1) != 11)
		return 11;
	offset = 20;
	var kept = holder.kept;
	if (kept == null || kept() != 21)
		return 12;
	if (notInlined(41) != 42)
		return 13;
	return 42;
}
