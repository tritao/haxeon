import std.StackTrace;
import std.thread.Thread;

class Target {
	public var value:Int = 42;

	public function new() {}

	public function run():Int
		return value;
}

enum Payload {
	Value(value:Int);
}

function resolveTarget(target:Target):Int
	return target.value;

function writeTarget(target:Target):Int {
	target.value = 1;
	return 0;
}

function callTarget(target:Target):Int
	return target.run();

function bindTarget(target:Target):Int {
	var call = target.run;
	return call();
}

function arrayLength(values:Array<Int>):Int
	return values.length;

function arrayRead(values:Array<Int>):Int
	return values[0];

function arrayWrite(values:Array<Int>):Int {
	values[0] = 1;
	return 0;
}

function enumRead(value:Payload):Int
	return switch value {
		case Value(n): n;
	};

function check():Bool {
	var checks:Array<Void->Int> = [
		() -> resolveTarget(null), () -> writeTarget(null),
		() -> callTarget(null), () -> bindTarget(null),
		() -> arrayLength(null), () -> arrayRead(null),
		() -> arrayWrite(null), () -> enumRead(null)
	];
	for (index in 0...checks.length) {
		var caught = false;
		try {
			checks[index]();
		} catch (error:Dynamic) {
			var stack = StackTrace.toString(StackTrace.exceptionStack());
			caught = '$error'.indexOf("Null access") >= 0 && stack.indexOf("WorkerNullAccess.hx line ") >= 0;
			if (index == 0)
				caught = caught && stack.indexOf("resolveTarget") >= 0;
			if (!caught)
				println('$error\n$stack');
		}
		if (!caught) {
			println("Null check failed at operation " + index);
			return false;
		}
	}
	// A completed catch must leave the thread's surrounding handler usable.
	try {
		try {
			throw "nested";
		} catch (error:Dynamic) {
			throw error;
		}
	} catch (error:Dynamic) {
		return '$error' == "nested";
	}
}

function main():Int {
	if (!check())
		return 1;
	var workers = [for (index in 0...4) Thread.spawn("null.access.worker", () -> {
		var passed = true;
		for (repeat in 0...8)
			if (!check())
				passed = false;
		return passed;
	})];
	for (worker in workers)
		if (!worker.wait(10.0))
			return 2;
	for (worker in workers)
		if (!worker.join())
			return 3;
	return 42;
}
