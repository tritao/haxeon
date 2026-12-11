// An array pattern in an array or a tuple element matches that element as an array and binds its names, as in Haxe.
class Main {
	static function grid(rows:Array<Array<Int>>):String
		return switch rows {
			case [[1, x], [_, 4]]: "corner " + x;
			case [[], _]: "empty first";
			case [row]: "one row of " + row.length;
			case _: "other";
		}

	static function pairStatement(a:Array<Int>, b:Int):String {
		switch [a, b] {
			case [[1, y], 3]:
				return "statement pair " + y;
			case _:
				return "statement no";
		}
	}

	static function main() {
		Sys.println(grid([[1, 2], [3, 4]]));
		Sys.println(grid([[1, 2], [3, 5]]));
		Sys.println(grid([[], [1]]));
		Sys.println(grid([[7, 8, 9]]));
		var a = [1, 2];
		Sys.println(switch [a, 3] {
			case [[1, y], 3]: "pair " + y;
			case _: "no";
		});
		Sys.println(pairStatement([1, 5], 3));
		Sys.println(pairStatement([2, 5], 3));
	}
}
