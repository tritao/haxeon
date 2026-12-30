// An abstract's `toString` is called where the abstract is the static type and a value becomes a String: concatenation and
// interpolation, private or not, with null for a nullable one that holds none. A value passed as Dynamic, held in an array
// or converted through a type parameter prints its underlying value, as in Haxe. Std.string is an ordinary function of a
// Dynamic in Haxeon, which Haxe's typer special-cases to call the abstract's `toString`: where the Haxe source calls it,
// this one interpolates.
abstract Cents(Int) from Int {
	public function toString():String
		return "$" + this;
}

abstract Name(String) from String {
	function toString():String
		return "<" + this + ">";
}

enum abstract Level(Int) {
	var Low = 1;
	var High = 2;

	public function toString():String
		return this == 1 ? "low" : "high";
}

class Main {
	static var calls = 0;

	static function show<T>(v:T):String
		return "" + v;

	static function counted():Null<Cents> {
		calls++;
		return 7;
	}

	static function main() {
		var c:Cents = 5;
		println("" + c);
		println('$c');
		println('$c');
		println((c:Dynamic));
		var d:Dynamic = c;
		println(d);
		println([c]);
		var l = High;
		println("" + l);
		println('${l}');
		println('${Low}');
		println(c + "x");
		var n:Null<Cents> = c;
		println("" + n);
		println('$n');
		n = null;
		println("" + n);
		var s:Null<Name> = null;
		println("" + s);
		var m:Name = "x";
		println("" + m);
		println(show((5:Cents)));
		println(["a" + (3:Cents), '${(4 : Cents)}!'].join(","));
		println("" + counted() + " after " + calls + " call");
	}
}
