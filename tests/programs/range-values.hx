// A range that is a value rather than a loop's head (in a local, as a block's result, behind an Iterator<Int>) iterates
// its numbers in loops and comprehensions, and a key-value comprehension can nest a range over a bound value.
import runtime.ValueText;

class Pairs {
	final keys:Array<String>;
	final values:Array<Int>;

	public function new(keys:Array<String>, values:Array<Int>) {
		this.keys = keys;
		this.values = values;
	}

	public function keyValueIterator():KeyValueIterator<String, Int> {
		var index = 0;
		return {hasNext: () -> index < keys.length,
			next: () -> {
				var entry = {key: keys[index], value: values[index]};
				index++;
				return entry;
			}
		};
	}
}

function main():Int {
	var local = 1...4, total = 0;
	for (value in local)
		total += value;
	if (total != 6)
		return 1;
	var limit = 3, blockTotal = 0;
	for (value in {
		var end = limit;
		0...end;
	})
		blockTotal += value;
	if (blockTotal != 3)
		return 2;
	var stepped:Iterator<Int> = 0...3, seen = "";
	while (stepped.hasNext())
		seen += stepped.next();
	if (seen != "012")
		return 3;
	if (ValueText.of([for (value in 1...4) value]) != "[1,2,3]")
		return 4;
	var held = 2...5;
	if (ValueText.of([for (value in held) value * 2]) != "[4,6,8]")
		return 5;
	var filtered:Iterator<Int> = 0...4;
	if (ValueText.of([for (value in filtered) if (value % 2 == 1) value]) != "[1,3]")
		return 6;
	var pairs = new Pairs(["a", "bb"], [1, 2]);
	if (ValueText.of([for (key => value in pairs) for (_ in 0...value) key]) != "[a,bb,bb]")
		return 7;
	return 42;
}
