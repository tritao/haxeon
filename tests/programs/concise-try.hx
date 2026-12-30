@:noReturn
function fail():Void {
	throw "failure";
}

function main():Int {
	try
		fail()
	catch (error:Exception) {
		return 42;
	}
}
