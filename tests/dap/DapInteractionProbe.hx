function main():Int { // @formatter:off: the debugger test addresses this file by line
	var total = 0;
	for (index in 0...5) {
		var candidate = index * 3;
		total = total + candidate;
		std.time.Clock.sleep(0.05);
	}
	return total;
}
