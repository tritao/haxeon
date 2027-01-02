// Array search and mutation methods: insert, remove, contains, indexOf, lastIndexOf, pop, shift, unshift, reverse, copy, concat.
class Box {
	public final id:Int;

	public function new(id:Int)
		this.id = id;
}

class Main {
	static function main():Void {
		var values = [2, 3, 2, 4, 2];
		Sys.println(values.indexOf(2) + " " + values.indexOf(4) + " " + values.indexOf(9));
		Sys.println(values.lastIndexOf(2) + " " + values.lastIndexOf(2, 3) + " " + values.lastIndexOf(2, -2) + " "
			+ values.lastIndexOf(2, 99) + " " + values.lastIndexOf(2, -20) + " " + values.lastIndexOf(9));
		Sys.println(values.contains(3) + " " + values.contains(99));

		Sys.println(values.remove(2) + " " + values.join(","));
		Sys.println(values.remove(99) + " " + values.join(","));

		values.insert(0, 10);
		values.insert(2, 20);
		values.insert(99, 30);
		values.insert(-1, 40);
		values.insert(-100, 50);
		Sys.println(values.join(","));

		values.unshift(1);
		Sys.println(values.join(","));
		Sys.println(values.shift() + " " + values.pop() + " " + values.join(","));

		var empty:Array<Int> = [];
		Sys.println((empty.pop() == null) + " " + (empty.shift() == null));

		var rev = [1, 2, 3, 4];
		rev.reverse();
		Sys.println(rev.join(","));
		var odd = [7, 8, 9];
		odd.reverse();
		Sys.println(odd.join(","));
		empty.reverse();
		Sys.println(empty.length);

		var copied = odd.copy();
		copied[0] = 99;
		Sys.println(odd.join(",") + " | " + copied.join(","));

		var joined = [1, 2].concat([3, 4]);
		var left = [5];
		var right = [6, 7];
		var both = left.concat(right);
		both.push(8);
		Sys.println(joined.join(",") + " | " + left.join(",") + " | " + right.join(",") + " | " + both.join(","));

		// Reference arrays compare by identity for indexOf, lastIndexOf, contains and remove.
		var a = new Box(1);
		var b = new Box(1);
		var c = new Box(2);
		var boxes = [a, c, a];
		Sys.println(boxes.indexOf(a) + " " + boxes.indexOf(b) + " " + boxes.lastIndexOf(a) + " " + boxes.contains(b));
		Sys.println(boxes.remove(b) + " " + boxes.remove(a) + " " + boxes.length + " " + boxes[0].id);
	}
}
