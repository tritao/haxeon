// What a Dynamic index writes into depends on the array, as on HashLink: an array literal written where Dynamic is expected
// holds Dynamic elements (any value can be stored), while a typed array keeps its element type behind Dynamic (a value of
// another type cannot be stored). The writes stay inside the array: Haxe grows it on a write past the end, where Haxeon
// throws (ADR 0031, tests/programs/array-write-out-of-range.hx).
class Main {
	static function main():Void {
		var literal:Dynamic = [1, 2, 3];
		literal[1] = "x";
		literal[2] = 2.5;
		Sys.println(literal + " " + literal[1] + " " + literal.length);
		var nested:Dynamic = [[1, 2], "a"];
		nested[0][1] = "deep";
		Sys.println(nested);
		var numbers:Array<Int> = [1, 2];
		var typed:Dynamic = numbers;
		typed[1] = 5;
		Sys.println(typed + " " + numbers);
		var words:Array<String> = ["s", "t"];
		var view:Dynamic = words;
		view[1] = "z";
		Sys.println(view);
		var floats:Array<Float> = [1.5, 0];
		var floatView:Dynamic = floats;
		floatView[1] = 2;
		Sys.println(floatView);
		var parsed:Dynamic = haxe.Json.parse('{"items":[1,2]}');
		parsed.items[1] = "w";
		Sys.println(parsed.items);
		try {
			typed[0] = "no";
			Sys.println("stored");
		} catch (error:Dynamic)
			Sys.println("rejected");
	}
}
