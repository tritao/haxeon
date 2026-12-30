import runtime.ValueText;
import std.Exception;
import std.StackTrace;

// Rethrowing a caught exception (even after inspecting or capturing it) must retain the original throw site's stack.
var recorded:String = "";

function originSite():Void {
	throw new Exception("boom");
}

function originStringThrow():Void {
	throw "raw-boom";
}

function invoke(fn:Void->Void):Void {
	fn();
}

function rethrowAsException():Void {
	try {
		originSite();
	} catch (error:Exception) {
		recorded = error.message;
		throw error;
	}
}

function rethrowAsDynamicViaClosure():Void {
	try {
		originSite();
	} catch (error:Dynamic) {
		// Same pattern as std.thread.Thread.body: read-only capture before rethrowing.
		invoke(() -> {
			recorded = ValueText.of(error);
		});
		throw error;
	}
}

function rethrowStringAsException():Void {
	try {
		originStringThrow();
	} catch (error:Exception) {
		recorded = error.message;
		throw error;
	}
}

function rethrowAfterReassign():Void {
	try {
		originSite();
	} catch (error:Exception) {
		error = new Exception("replaced");
		throw error;
	}
}

function checkPreserved(run:Void->Void, expectedMessage:String, expectedFrame:String):Bool {
	recorded = "";
	try {
		run();
	} catch (error:Exception) {
		#if wasm
		return error.message == expectedMessage && recorded == expectedMessage;
		#else
		var stack = StackTrace.format(StackTrace.exceptionStack());
		return error.message == expectedMessage && recorded == expectedMessage
			&& stack.utf8Bytes().indexOf(expectedFrame) >= 0;
		#end
	}
	return false;
}

function checkReplaced():Bool {
	try {
		rethrowAfterReassign();
	} catch (error:Exception) {
		#if wasm
		return error.message == "replaced";
		#else
		var stack = StackTrace.format(StackTrace.exceptionStack());
		return error.message == "replaced" && stack.utf8Bytes().indexOf("rethrowAfterReassign") >= 0
			&& stack.utf8Bytes().indexOf("originSite") < 0;
		#end
	}
	return false;
}

function main():Int {
	if (!checkPreserved(rethrowAsException, "boom", "originSite"))
		return 1;
	if (!checkPreserved(rethrowAsDynamicViaClosure, "boom", "originSite"))
		return 2;
	if (!checkPreserved(rethrowStringAsException, "raw-boom", "originStringThrow"))
		return 3;
	if (!checkReplaced())
		return 4;
	return 42;
}
