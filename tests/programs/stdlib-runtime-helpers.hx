// String.findLast, Int64.fromFloat, runtime.SystemRandom, which Wasm implements
// without the HashLink runtime; the parity suite checks both Wasm targets against HL.
import runtime.SystemRandom;

function lastBefore(text:String, needle:String, before:Int):Int {
	var found = text.findLast(needle, text.utf8Bytes().textIndex(before));
	return found == null ? -1 : found.offset();
}

function lastIndexOf():Int {
	var text = "abcabc", bytes = text.utf8Bytes();
	return bytes.lastIndexOf("bc") == 4 && lastBefore(text, "bc", 3) == 1 && lastBefore(text, "bc", 6) == 4
		&& lastBefore(text, "abc", 3) == 0 && bytes.lastIndexOf("x") == -1 && bytes.lastIndexOf("") == 6
		&& lastBefore(text, "", 2) == 2 && lastBefore(text, "bc", 0) == -1
		&& "ab".utf8Bytes().lastIndexOf("abc") == -1 ? 0 : 1;
}

function fromFloat():Int {
	return std.Int64.compare(std.Int64.fromFloat(42.9), std.Int64.ofInt(42)) == 0
		&& std.Int64.compare(std.Int64.fromFloat(-42.9), std.Int64.ofInt(-42)) == 0
		&& std.Int64.toFloat(std.Int64.fromFloat(9007199254740991.0)) == 9007199254740991.0
		&& std.Int64.compare(std.Int64.fromFloat(4294967296.0), std.Int64.make(1, 0)) == 0 ? 0 : 2;
}

function random():Int {
	if (SystemRandom.next(0) != 0 || SystemRandom.next(-5) != 0 || SystemRandom.next(1) != 0)
		return 4;
	var seen = [false, false, false, false];
	for (index in 0...200) {
		var value = SystemRandom.next(4);
		if (value < 0 || value >= 4)
			return 4;
		seen[value] = true;
	}
	return seen.indexOf(false) < 0 ? 0 : 4;
}

function main():Int {
	var failures = lastIndexOf() | fromFloat() | random();
	return failures == 0 ? 42 : failures;
}
