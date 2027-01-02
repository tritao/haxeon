// Array.filter, Array.map, Array.sort and Array.join on primitives, strings, objects, nested arrays and empty arrays.
class Entry {
	public final key:Int;
	public final label:String;

	public function new(key:Int, label:String) {
		this.key = key;
		this.label = label;
	}
}

class Main {
	static function compareStrings(a:String, b:String):Int
		return a < b ? -1 : (a > b ? 1 : 0);

	static function main():Void {
		var nums = [5, 1, 4, 2, 3, 2];
		var threshold = 2;
		var filtered = nums.filter(x -> x > threshold);
		Sys.println(filtered.join(","));
		Sys.println(nums.filter(x -> x > 100).join(","));

		var mapped = filtered.map(x -> "n" + (x * 10));
		Sys.println(mapped.join(":"));

		var empty:Array<Int> = [];
		Sys.println(empty.filter(x -> x > 0).length + " " + empty.map(x -> x + 1).length + " " + empty.join(","));

		var ascending = nums.copy();
		ascending.sort((a, b) -> a - b);
		Sys.println(ascending.join(","));

		var descending = nums.copy();
		descending.sort((a, b) -> b - a);
		Sys.println(descending.join(","));

		var one = [42];
		one.sort((a, b) -> a - b);
		empty.sort((a, b) -> a - b);
		Sys.println(one.join(",") + " " + empty.length);

		var words = ["pear", "apple", "fig", "banana", "apple"];
		words.sort(compareStrings);
		Sys.println(words.join(","));

		var entries = [new Entry(3, "c"), new Entry(1, "a"), new Entry(2, "b")];
		entries.sort((a, b) -> a.key - b.key);
		Sys.println(entries.map(e -> e.key + ":" + e.label).join(" "));

		var matrix = [[1, 2, 3], [], [4, 5], [6]];
		var nonEmpty = matrix.filter(row -> row.length > 0);
		var sums = nonEmpty.map(row -> {
			var total = 0;
			for (v in row)
				total += v;
			return total;
		});
		Sys.println(sums.join(","));
	}
}
