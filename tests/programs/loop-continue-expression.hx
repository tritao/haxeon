// A `continue` in a switch used as a value stays in its loop: a `while (true)` it is in still cannot finish, so the
// function needs no return after it. A `break` there, or in a nested loop's condition, still ends the loop.
function firstEven(values:Array<Int>):Int {
	var index = 0;
	while (true) {
		var value = values[index++];
		var even = switch value % 2 {
			case 0: value;
			default: continue;
		};
		return even;
	}
}

function countUntilZero(values:Array<Int>):Int {
	var count = 0, index = 0;
	while (true) {
		var value = switch values[index++] {
			case 0: break;
			case other: other;
		};
		for (_ in 0...value)
			count++;
	}
	return count;
}

function main():Int {
	if (firstEven([1, 3, 4, 5]) != 4)
		return 1;
	if (countUntilZero([2, 3, 0, 9]) != 5)
		return 2;
	return 42;
}
