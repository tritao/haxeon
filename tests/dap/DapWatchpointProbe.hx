function main():Int { // @formatter:off: the debugger test addresses this file by line
	var watched = 0;
	for (index in 1...4) {
		watched = index * 10;
		std.time.Clock.sleep(0.05);
	}
	return watched;
}
