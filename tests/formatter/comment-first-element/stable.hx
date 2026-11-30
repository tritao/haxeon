// A comment first in an expanded literal leaves its elements at the element base.
function main():Void {
	for (body in [
		// First.
		"one",
		"two",
	])
		trace(body);
	var list = [
		// Leading.
		"one",
		// Between.
		"two",
	];
}
