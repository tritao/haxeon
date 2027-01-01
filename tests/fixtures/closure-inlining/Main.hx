// What the inliner makes free on HashLink (ADR 0028): each case passes a capturing lambda to a small function that calls it,
// and a thousand rounds of it ask the collector for nothing. `ClosureInliningMain` compiles this, checks the IR of the `@:keep`
// cases and runs it.
import std.memory.Collector;

class Context {
	public var style:Int = 0;

	public function new() {}

	public function withStyle<T>(next:Int, build:Void->T):T {
		// A guard as `BuildContext.withStyleParent` has: the null test of the callback must not keep the closure.
		if (next < 0 || build == null)
			throw "a style and a build callback are required";
		var previous = style;
		style = next;
		defer style = previous;
		return build();
	}
}

@:keep function styled(context:Context, k:Int):Int
	return context.withStyle(3, () -> context.style + k);

@:keep function nestedStyles(context:Context, k:Int):Int
	return context.withStyle(1, () -> context.style + context.withStyle(2, () -> context.style * k));

@:keep function accumulated(context:Context, k:Int):Int {
	var sum = k;
	context.withStyle(5, () -> {
		sum += context.style;
		return sum;
	});
	return sum;
}

@:keep function chained(k:Int):Int {
	var start:Result<Int, Int> = Ok(k);
	return start.map(v -> v + k)
		.andThen(v -> v > 0 ? Ok(v * 2) : Err(v - k))
		.mapErr(error -> error + k)
		.unwrapOr(-k);
}

@:keep function mayThrow(context:Context, k:Int):Int
	return context.withStyle(4, () -> {
		if (k > 1000000)
			throw "too big";
		return context.style + k;
	});

@:noInline function bumped(x:Int):Int
	return x + 1;

@:keep function calls(k:Int):Int
	return bumped(k);

function round(context:Context, k:Int):Int
	return styled(context, k) + nestedStyles(context, k) + accumulated(context, k) + chained(k) + calls(k);

function main():Int {
	var context = new Context();
	context.style = 2;
	var total = 0;
	for (k in 0...100)
		total += round(context, k);
	var before = Collector.allocations();
	for (k in 0...1000)
		total += round(context, k);
	var allocated = Collector.allocations() - before;
	if (allocated != 0) {
		println('allocated $allocated objects in 1000 rounds');
		return 1;
	}
	var expected = 0;
	for (k in 0...100)
		expected += 3 + k + 1 + 2 * k + k + 5 + (k > 0 ? 4 * k : -k) + k + 1;
	for (k in 0...1000)
		expected += 3 + k + 1 + 2 * k + k + 5 + (k > 0 ? 4 * k : -k) + k + 1;
	if (total != expected || context.style != 2) {
		println('got $total, expected $expected, style ${context.style}');
		return 2;
	}
	if (mayThrow(context, 1) != 5 || context.style != 2)
		return 3;
	try {
		mayThrow(context, 2000000);
		return 4;
	} catch (_:std.Exception) {}
	return context.style == 2 ? 42 : 5;
}
