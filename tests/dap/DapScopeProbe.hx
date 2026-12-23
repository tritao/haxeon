function main():Int { // @formatter:off: the debugger test addresses this file by line
	var value = 10;
	if (true) {
		var value = 20;
		var inside = value + 1;
		println("inside");
	}
	var after = value + 1;
	println("after");
	for (index in 0...1) {
		var loopOnly = index + 30;
		println("loop");
	}
	println("post-loop");
	try {
		throw "boom";
	} catch (error:std.Exception) {
		var catchOnly = error.message;
		println("catch");
	}
	println("post-catch");
	return after;
}
