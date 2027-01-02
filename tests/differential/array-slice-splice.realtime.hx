// Array.slice and Array.splice across positive, negative, clamped and out-of-range bounds on Int, String and nested arrays.
class Main {
	static function fmtInts(values:Array<Int>):String
		return "[" + values.join(",") + "]";

	static function fmtStrings(values:Array<String>):String
		return "[" + values.join(",") + "]";

	static function fmtNested(values:Array<Array<Int>>):String
		return "[" + [for (item in values) fmtInts(item)].join(";") + "]";

	static function main():Void {
		var nums = [10, 20, 30, 40, 50];
		println(fmtInts(nums.slice(1, 4)));
		println(fmtInts(nums.slice(2)));
		println(fmtInts(nums.slice(-2)));
		println(fmtInts(nums.slice(-4, -1)));
		println(fmtInts(nums.slice(-20, 2)));
		println(fmtInts(nums.slice(1, 99)));
		println(fmtInts(nums.slice(3, 1)));
		println(fmtInts(nums.slice(5)));
		println(fmtInts(nums.slice(0, 0)));
		println(fmtInts(nums));

		var empty:Array<Int> = [];
		println(fmtInts(empty.slice(0, 2)));
		println(fmtInts(empty.slice(-1)));

		// splice mutates in place, preserves alias identity and returns removed elements.
		var alias = nums;
		println(fmtInts(nums.splice(1, 2)) + " -> " + fmtInts(alias));
		println(fmtInts(nums.splice(-2, 1)) + " -> " + fmtInts(alias));
		println(fmtInts(nums.splice(-10, 1)) + " -> " + fmtInts(alias));
		println(fmtInts(nums.splice(0, 0)) + " -> " + fmtInts(alias));
		println(fmtInts(nums.splice(0, -3)) + " -> " + fmtInts(alias));
		println(fmtInts(nums.splice(5, 2)) + " -> " + fmtInts(alias));
		println(fmtInts(nums.splice(0, 10)) + " -> " + fmtInts(alias));
		println(fmtInts(empty.splice(0, 3)));

		var words = ["a", "b", "c", "d"];
		println(fmtStrings(words.slice(-3, -1)));
		println(fmtStrings(words.splice(1, 2)) + " -> " + fmtStrings(words));

		var nested = [[1, 2], [3], [4, 5, 6]];
		var sub = nested.slice(1);
		sub[0].push(9);
		println(fmtNested(nested));
		println(fmtNested(nested.splice(-2, 1)) + " -> " + fmtNested(nested));
	}
}
