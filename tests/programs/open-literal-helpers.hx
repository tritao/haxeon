// An object literal's structure is open while its body is typed (docs/design/STRUCTURE_VALUES.md, slice 5): what is generated
// for a type of its own (a generic specialization, a map key's) closes it there first, so its name is final when the helper is
// named. A structure compares by identity and has no equality or hash helper (slice 4a): equal literals are two keys.

class Bag<T> {
	public var items:Array<T> = [];

	public function new() {}

	public function add<U>(item:T, tag:U):U {
		items.push(item);
		return tag;
	}
}

function first<T>(items:Array<T>):T
	return items[0];

function keep<T>(value:T):Array<T>
	return [value];

function main():Int {
	var point = {x: 1, y: 2};
	var kept = keep(point);
	var total = kept[0].x + first(kept).y;
	var bag = new Bag<{x:Int, y:Int}>();
	var tag = {name: "t"};
	total += bag.add(point, tag).name.length + bag.items.length;
	var listed = [{k: 3}];
	total += first(listed).k;
	var a = {x: 1, y: "a"};
	var b = {x: 1, y: "a"};
	if (a != b)
		total += 10;
	if (a == a)
		total += 10;
	var counts = new Map();
	counts.set(a, 5);
	total += (counts.get(a) ?? 0) + (counts.get(b) ?? 0);
	return total + [a, b].indexOf(b) * 9;
}
