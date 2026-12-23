function value():Int { // @formatter:off: the debugger test addresses this file by line
	var result = 43;
	if (true) {
		var scoped = result + 100;
		result = scoped - 99;
		scoped = scoped + 0;
	}
	result = result - 1;
	try {
		throw "patched-probe";
	} catch (error:Int) {
		result = 0;
	} catch (error:std.Exception) {
		result = result + 0;
	}
	return result;
}
