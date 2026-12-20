function main():Int { // @formatter:off: the debugger test addresses this file by line
	var total = 0;
	for (index in 0...3) {
		var doubled = index * 2;
		total = total + doubled;
		std.time.Clock.sleep(0.05);
	}
	return total;
}
