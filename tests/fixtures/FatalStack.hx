import std.process.Environment;
import std.thread.Thread;
import std.time.Clock;

@:hlNative("crash_test", "fault") extern function nativeFault(address:Int):Void;
@:hlNative("crash_test", "stack_overflow") extern function nativeOverflow():Void;

function resolveTarget():Void
	nativeFault(1);

function runPlanner():Void
	resolveTarget();

function main():Int {
	var mode = Environment.arguments()[0];
	if (mode == "main")
		runPlanner();
	else if (mode == "worker") {
		Thread.spawn("test.worker", () -> {
			try {
				runPlanner();
			} catch (error:Dynamic) {
				println("unexpected catch");
			}
		});
		while (true)
			Clock.sleep(1.0);
	} else if (mode == "overflow") {
		Thread.spawn("test.overflow", nativeOverflow);
		while (true)
			Clock.sleep(1.0);
	} else {
		println("ready");
		while (true)
			Clock.sleep(1.0);
	}
	return 0;
}
