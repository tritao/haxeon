// Haxe accepts code after a try whose every branch returns; Haxeon warns (W1007) and builds it.
function pick(fail:Bool):Int {
	try {
		if (fail)
			throw "failed";
		return 42;
	} catch (_:Exception) {
		return 40;
	}
	return 0;
}

function main():Int
	return pick(false);
