import haxeon.ui.core.NodeId;
import std.test.Expect;

/**
 * Deletion repairs wraparound clusters and keeps removals allocation free after growth; a walk by index sees each
 * member once, and a removal moves the last member into the gap.
 */
@:test function idSets():Void {
	var set = new IdSet(16);
	for (id in [15, 31, 47, 63]) set.add(id);
	if (!set.remove(31) || set.remove(31) || set.count() != 3 || !set.has(15) || !set.has(47)
		|| !set.has(63)) {
		return Expect.fail("check 1");
	}
	if (!set.remove(15) || !set.has(47) || !set.has(63) || set.count() != 2) return Expect.fail("check 2");
	set.clear();
	for (index in 0...1024) set.add(index * 16 + 15);
	var missing = false;
	Expect.noAllocations("id-set-removals", () -> {
		for (index in 0...1024) {
			if (index % 3 == 0 && !set.remove(index * 16 + 15))
				missing = true;
		}
	});
	if (missing) return Expect.fail("check 3");
	for (index in 0...1024) {
		if (set.has(index * 16 + 15) != (index % 3 != 0)) return Expect.fail("check 5");
	}
	if (set.count() != 682) return Expect.fail("check 6");
	var walked = 0, sum = 0, expected = 0;
	for (index in 0...1024) {
		if (index % 3 != 0) expected += index * 16 + 15;
	}
	for (index in 0...set.count()) {
		var id = set.at(index);
		if (!set.has(id)) return Expect.fail("check 7");
		walked++;
		sum += id;
	}
	if (walked != 682 || sum != expected) return Expect.fail("check 8");
	var copy:Array<Int> = [];
	set.copyTo(copy);
	if (copy.length != 682 || copy[0] != set.at(0)) return Expect.fail("check 9");
	set.clear();
	for (id in [5, 6, 7]) set.add(id);
	set.remove(5);
	if (set.count() != 2 || set.at(0) != 7 || set.at(1) != 6) return Expect.fail("check 10");
	set.clear();
	return set.count() == 0 && !set.has(31) && set.add(31) && set.remove(31) && !set.remove(31) ? 42 : 7;
}
