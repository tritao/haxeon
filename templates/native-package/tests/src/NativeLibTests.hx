/** Checks `NativeLib.add` calls into C. */
@:test function callsNativeC():Void {
	if (NativeLib.add(20, 22) != 42)
		throw "unexpected native sum";
}
