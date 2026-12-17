// Haxe loops over an abstract, in a for or a comprehension, through the iterator() or keyValueIterator() it declares; and an
// empty `new Map()` takes the key and value types of the map the abstract it is assigned to converts from.
abstract Scores(Map<String, Int>) from Map<String, Int> {
	public inline function iterator():Iterator<Int>
		return this.iterator();

	public inline function keyValueIterator():KeyValueIterator<String, Int>
		return this.keyValueIterator();
}

abstract Countdown(Int) from Int {
	public function iterator():Iterator<Int> {
		var next = this;
		return {hasNext: () -> next > 0, next: () -> next--};
	}
}

function main():Int {
	var scores:Scores = ["a" => 10, "b" => 20];
	var total = 0;
	for (score in scores)
		total += score;
	for (name => score in scores)
		if (name == "b")
			total += score - 20;
	var steps = 0;
	for (step in (3:Countdown))
		steps += step;
	var empty:Scores = new Map();
	for (_ in empty)
		total += 100;
	var doubled = [for (score in scores) score * 2];
	var renamed = [for (name => score in scores) name + name => score];
	return total + steps + doubled.length + (renamed["bb"] ?? 0) - 16;
}
