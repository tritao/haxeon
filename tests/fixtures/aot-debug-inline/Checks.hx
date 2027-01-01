// Small functions of another file, which the Haxe compiler inlines into their callers, one inside the other (ADR 0026).

inline function check(value:Int):Int {
	if (value > 9)
		throw "large";
	return value;
}

inline function twice(value:Int):Int
	return check(value) * 2;
