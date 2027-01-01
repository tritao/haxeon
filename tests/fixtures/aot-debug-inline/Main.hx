// Two copies of the inlined helpers of Checks.hx in one function: each stack names the line of its own call, and the debuggers
// show every inlined frame (tests/integration/test-aot-debug-inline.sh).

import Checks;
import std.StackTrace;

function step(value:Int):Int {
	var first = Checks.twice(value);
	var second = Checks.twice(value + 5);
	return first + second;
}

function frames():String {
	var names = [];
	for (frame in StackTrace.exceptionStack())
		if (frame.method != null && frame.file != null)
			names.push('${frame.method}:${frame.file}:${frame.line}');
	return names.join(" < ");
}

function attempt(value:Int):Void {
	try {
		println('sum ${step(value)}');
	} catch (error:Exception) {
		println('${error.message}: ${frames()}');
	}
}

function main():Int {
	attempt(20);
	attempt(6);
	attempt(1);
	return 0;
}
