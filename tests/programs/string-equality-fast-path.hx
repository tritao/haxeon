// String == decides one object, null on either side and different lengths inline on HashLink, and calls the runtime only
// for two Strings of one length: each case answers as the runtime would.
function copy(text:String):String {
	var buffer = new std.text.StringBuilder();
	buffer.append(text);
	return buffer.toString();
}

function same(left:Null<String>, right:Null<String>):Bool
	return left == right;

function main():Int {
	var text = copy("answer"), empty = copy(""), none:Null<String> = null;
	var checks = [
		same(text, text),
		same(text, copy("answer")),
		same(empty, ""),
		same(none, null),
		!same(text, none),
		!same(none, text),
		!same(text, "answers"),
		!same(text, "answeR"),
		!same(text, "Answer"),
		!same(empty, text),
		!same("é", "e")
	];
	for (index in 0...checks.length)
		if (!checks[index])
			return index + 1;
	return 42;
}
