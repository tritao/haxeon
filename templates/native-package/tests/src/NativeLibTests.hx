import std.test.Expect;

/** Checks `NativeLib.add` calls into C. */
@:test function callsNativeC():Void
	Expect.equal(NativeLib.add(20, 22), 42);
