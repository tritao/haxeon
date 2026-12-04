// An Int is a Float to a type test: a whole number read from JSON, or an Int held as Dynamic. Int64 is not, and a Float is
// never an Int, even a whole one.
function main():Int {
	var parsed:Dynamic = haxe.Json.parse('{"whole": 1, "fraction": 1.5}');
	var direct:Dynamic = 1;
	var a = Std.isOfType(parsed.whole, Float),
		b = Std.isOfType(parsed.fraction, Float),
		c = Std.isOfType(direct, Float),
		d = Std.isOfType(parsed.whole, Int),
		e = parsed.whole is Float;
	var wide:Dynamic = haxe.Int64.make(0, 1), whole:Dynamic = 2.0;
	return a && b && c && d && e && !Std.isOfType(wide, Float) && !Std.isOfType(1.5, Int) && !(whole is Int) ? 42 : 1;
}
