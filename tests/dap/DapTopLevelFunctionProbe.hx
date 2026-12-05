function worker(value:Int):Int { // @formatter:off: the debugger test addresses this file by line
	return value + 1;
}

function main():Int {
	return worker(41);
}
