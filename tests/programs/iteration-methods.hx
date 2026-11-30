// Iteration methods (ADR 0007 section 22): an array's eager ones, an iterator's lazy map and filter, and the searches that stop
// as soon as they know.

function main():Int {
	var values = [3, 1, 4, 1, 5, 9, 2, 6];
	if (values.fold(0, (sum, value) -> sum + value) != 31
		|| values.fold("", (text, value) -> text + value) != "31415926")
		return 1;
	if (!values.any(value -> value > 8) || values.any(value -> value > 9) || ([]:Array<Int>).any(_ -> true))
		return 2;
	if (!values.all(value -> value > 0) || values.all(value -> value > 1) || !([]:Array<Int>).all(_ -> false))
		return 3;
	if (values.count(value -> value == 1) != 2 || values.find(value -> value > 4) != 5
		|| values.find(value -> value > 9) != null)
		return 4;
	if (values.findIndex(value -> value == 4) != 2 || values.findIndex(value -> value == 7) != -1)
		return 5;
	if ([1, 2, 3].flatMap(value -> [for (_ in 0...value) value]).join(",") != "1,2,2,3,3,3")
		return 6;

	// Lazy: nothing is mapped or tested until the iterator is read, and a search stops at what it finds.
	var mapped = 0;
	var doubled = values.iterator().map(value -> {
		mapped++;
		value * 2;
	});
	if (mapped != 0 || doubled.next() != 6 || mapped != 1)
		return 7;
	var evens = values.iterator().filter(value -> value % 2 == 0).toArray();
	if (evens.join(",") != "4,2,6")
		return 8;
	var tested = 0;
	var found = values.iterator().find(value -> {
		tested++;
		value == 4;
	});
	if (found != 4 || tested != 3)
		return 9;
	var chained = values.iterator().filter(value -> value > 2).map(value -> value * 10);
	if (chained.fold(0, (sum, value) -> sum + value) != 270 || chained.hasNext())
		return 10;
	if (!values.iterator().any(value -> value == 9) || values.iterator().all(value -> value < 9)
		|| values.iterator().count(value -> value > 3) != 4)
		return 11;
	return 42;
}
