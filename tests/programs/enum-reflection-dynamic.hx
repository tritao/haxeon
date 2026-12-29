// Type.enumIndex, Type.enumConstructor and Type.enumParameters of a value whose enum is known only at run time answer what
// they answer where the enum is known (runtime.EnumOf): plain, payload, generic, nested, Void-payload and single-case enums,
// and one read back from a Dynamic array. A value of no enum, null included, throws.
enum Color {
	Red;
	Green(level:Int);
	Blue(name:String, alpha:Float);
}

enum Box<T> {
	Empty;
	Full(item:T);
}

enum Single {
	Only(value:Int);
}

enum Signal {
	Nested(color:Color, values:Array<Int>, maybe:Null<Int>);
}

function same<T>(value:T, index:Int, name:String, parameters:Array<Dynamic>):Bool {
	var held:Dynamic = value;
	return Type.enumIndex(held) == index && Type.enumConstructor(held) == name
		&& Std.string(Type.enumParameters(held)) == Std.string(parameters);
}

function throws(value:Dynamic):Bool {
	try {
		Type.enumIndex(value);
		return false;
	} catch (_:Dynamic) {}
	try {
		Type.enumConstructor(value);
		return false;
	} catch (_:Dynamic) {}
	try {
		Type.enumParameters(value);
		return false;
	} catch (_:Dynamic) {}
	return true;
}

function main():Int {
	for (color in [Red, Green(2), Blue("b", 0.5)])
		if (!same(color, Type.enumIndex(color), Type.enumConstructor(color), Type.enumParameters(color)))
			return 1;
	var boxes:Array<Box<Int>> = [Empty, Full(3)], names:Array<Box<String>> = [Full("x"), Empty];
	for (box in boxes)
		if (!same(box, Type.enumIndex(box), Type.enumConstructor(box), Type.enumParameters(box)))
			return 2;
	for (box in names)
		if (!same(box, Type.enumIndex(box), Type.enumConstructor(box), Type.enumParameters(box)))
			return 3;
	if (!same(Only(1), 0, "Only", [1]))
		return 4;
	for (signal in [Nested(Blue("n", 2), [1, 2], null), Nested(Red, [], 7)])
		if (!same(signal, Type.enumIndex(signal), Type.enumConstructor(signal), Type.enumParameters(signal)))
			return 5;
	var done:Box<Void> = Full();
	if (!same(done, 1, "Full", []) || Type.enumParameters(done).length != 0)
		return 9;
	var values:Array<Dynamic> = [Blue("c", 1), Full(Red)];
	if (Type.enumIndex(values[0]) != 2 || Type.enumConstructor(values[1]) != "Full")
		return 6;
	var inner:Dynamic = Type.enumParameters(values[1])[0];
	if (Type.enumConstructor(inner) != "Red" || Type.enumParameters(values[0])[0] != "c")
		return 7;
	if (!throws(null) || !throws(5) || !throws("Red") || !throws(new std.text.StringBuilder()))
		return 8;
	return 42;
}
