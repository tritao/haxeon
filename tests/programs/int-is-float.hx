// An Int is a Float to a type test: a whole number read from JSON, or an Int held as Dynamic. Int64 is not, and a Float is
// never an Int, even a whole one.
import compiler.core.DynamicJson;

function main():Int {
	var parsed:Dynamic = DynamicJson.parse('{"whole": 1, "fraction": 1.5}');
	var direct:Dynamic = 1;
	var a = (parsed.whole is Float),
		b = (parsed.fraction is Float),
		c = (direct is Float),
		d = (parsed.whole is Int),
		e = parsed.whole is Float;
	var wide:Dynamic = std.Int64.make(0, 1), whole:Dynamic = 2.0;
	return a && b && c && d && e && !(wide is Float) && !(1.5 is Int) && !(whole is Int) ? 42 : 1;
}
