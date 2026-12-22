function caughtThrow():Int { // @formatter:off: the debugger test addresses this file by line
	try {
		throw "caught-probe";
	} catch (error:Int) {
		return 0;
	} catch (error:std.Exception) {
		return 12;
	}
}

function uncaughtThrow():Int {
	throw "uncaught-probe";
}

function main():Void {
	var marker = caughtThrow();
	if (marker != 12)
		throw "bad-catch";
	uncaughtThrow();
}
