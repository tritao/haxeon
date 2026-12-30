// Built-in methods typed through their declarations (ADR 0020): optional arguments that are null only at run time, evaluated
// once and in order, methods read as values, and named arguments; Array.slice's optional end likewise.
class Main {
	static var reads = 0;

	static function text():String {
		reads++;
		return "hello world";
	}

	static function values():Array<Int> {
		reads++;
		return [1, 2, 3, 4];
	}

	static function maybe(value:Int, present:Bool):Null<Int>
		return present ? value : null;

	static function main():Int {
		var s = "hello world";
		if (s.split(" ").length != 2 || !s.contains("o w") || s.utf8Bytes().indexOf("o", 5) != 7)
			return 1;
		// Each receiver is evaluated once, whether the optional argument is present or not.
		reads = 0;
		if (text().padStart(12, "*") != "*hello world" || text().split(" ")[1] != "world" || reads != 2)
			return 2;
		reads = 0;
		if (values().slice(1).length != 3 || values().slice(1, maybe(2, false)).length != 3
			|| values().slice(1, maybe(2, true)).length != 1 || reads != 3)
			return 3;
		// A method read as a value, and named arguments.
		var parts = s.split, find = s.find;
		if (parts("o").length != 3 || find("w") == null || find("x") != null)
			return 4;
		if (s.split(delimiter: " ").length != 2 || s.padEnd(width: 12, fill: "!") != "hello world!")
			return 5;
		return 42;
	}
}
