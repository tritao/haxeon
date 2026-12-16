// A function's argument converts contravariantly: one that wants `{a:Int, b:Int}` cannot take the `{a:Int}` a
// `({a:Int}) -> Int` is called with. Haxe reports "{ a : Int } has no field b".
typedef Narrow = {a:Int};
typedef Wide = {a:Int, b:Int};

class Main {
	static function main() {
		var readB = (value:Wide) -> value.b;
		var reader:(Narrow) -> Int = readB;
		Sys.println(reader({a: 1}));
	}
}
