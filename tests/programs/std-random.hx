import std.random.Random;

// std.random: a seeded generator gives the same values on every target (xoshiro128**, checked against an independent
// implementation), within each call's bounds.
function main():Int {
	var random = new Random(42);
	var first = [for (_ in 0...5) random.nextInt()];
	if (first.join(",") != "-1457644372,544945897,479756282,-794829154,339756180")
		return 1;
	var again = new Random(42);
	for (value in first)
		if (again.nextInt() != value)
			return 2;
	var counts = [0, 0, 0];
	for (_ in 0...3000) {
		var unit = random.float(), digit = random.int(10), die = random.range(1, 6), slot = random.int(3);
		if (unit < 0 || unit >= 1 || digit < 0 || digit > 9 || die < 1 || die > 6)
			return 3;
		counts[slot]++;
	}
	// Each of three slots gets about a third of 3000.
	for (count in counts)
		if (count < 850 || count > 1150)
			return 4;
	var cards = [for (value in 0...10) value];
	random.shuffle(cards);
	var sorted = cards.copy();
	sorted.sort((left, right) -> left - right);
	if (sorted.join(",") != "0,1,2,3,4,5,6,7,8,9" || cards.join(",") == sorted.join(","))
		return 5;
	if (["a", "b"].indexOf(random.pick(["a", "b"])) < 0 || random.range(7, 7) != 7)
		return 6;
	var heads = 0;
	for (_ in 0...1000)
		if (random.bool())
			heads++;
	if (heads < 400 || heads > 600)
		return 7;
	var failed = 0;
	for (action in [() -> random.int(0), () -> random.range(2, 1), () -> random.pick([])])
		try
			action()
		catch (_:Exception)
			failed++;
	return failed == 3 ? 42 : 8;
}
