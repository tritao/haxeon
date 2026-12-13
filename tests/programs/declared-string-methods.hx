// The native String methods typed through their declarations (ADR 0020): optional arguments that are null only at run time,
// evaluated once and in order, methods read as values, and named arguments; Array.slice's optional end likewise.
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
		if (s.indexOf("o") != 4 || s.indexOf("o", 5) != 7 || s.indexOf("o", maybe(5, true)) != 7
			|| s.indexOf("o", maybe(5, false)) != 4)
			return 1;
		if (s.lastIndexOf("o") != 7 || s.lastIndexOf("o", 6) != 4 || s.lastIndexOf("o", maybe(6, false)) != 7)
			return 2;
		if (s.substring(6) != "world" || s.substring(0, maybe(5, true)) != "hello"
			|| s.substring(6, maybe(0, false)) != "world")
			return 3;
		if (s.substr(-5) != "world" || s.substr(0, maybe(5, true)) != "hello"
			|| s.substr(6, maybe(0, false)) != "world")
			return 4;
		if (s.charAt(4) != "o" || s.charCodeAt(0) != "h".code || s.split(" ").length != 2)
			return 5;
		// Each receiver is evaluated once, whether the optional argument is present or not.
		reads = 0;
		if (text().substring(6, maybe(0, false)) != "world" || text().indexOf("o", maybe(5, false)) != 4 || reads != 2)
			return 6;
		reads = 0;
		if (values().slice(1).length != 3 || values().slice(1, maybe(2, false)).length != 3 || reads != 2)
			return 7;
		// A method read as a value, and named arguments.
		var at = s.charAt, find = s.indexOf;
		if (at(0) != "h" || find("w") != 6)
			return 8;
		if (s.substring(startIndex: 6) != "world" || s.indexOf(str: "o", startIndex: 5) != 7)
			return 9;
		// Single-byte searches include the last byte and respect the starting offset.
		if (s.indexOf("h", -1) != 0 || s.indexOf("h", 1) != -1 || s.indexOf("d", s.length - 1) != s.length - 1
			|| s.indexOf("d", s.length) != -1 || s.indexOf("x") != -1 || s.indexOf("é") != -1)
			return 10;
		return 42;
	}
}
