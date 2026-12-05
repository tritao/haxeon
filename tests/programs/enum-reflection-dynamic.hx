// Type.enumIndex and Type.enumConstructor of a value whose enum is known only at run time answer what they answer where
// the enum is known (runtime.EnumOf): plain, payload, generic and single-case enums, one read back from a Dynamic array.
// A value of no enum, null included, throws.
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

function same<T>(value:T, index:Int, name:String):Bool {
	var held:Dynamic = value;
	return Type.enumIndex(held) == index && Type.enumConstructor(held) == name;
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
	return true;
}

function main():Int {
	for (color in [Red, Green(2), Blue("b", 0.5)])
		if (!same(color, Type.enumIndex(color), Type.enumConstructor(color)))
			return 1;
	var boxes:Array<Box<Int>> = [Empty, Full(3)], names:Array<Box<String>> = [Full("x"), Empty];
	for (box in boxes)
		if (!same(box, Type.enumIndex(box), Type.enumConstructor(box)))
			return 2;
	for (box in names)
		if (!same(box, Type.enumIndex(box), Type.enumConstructor(box)))
			return 3;
	if (!same(Only(1), 0, "Only"))
		return 4;
	var values:Array<Dynamic> = [Blue("c", 1), Full(Red)];
	if (Type.enumIndex(values[0]) != 2 || Type.enumConstructor(values[1]) != "Full")
		return 5;
	if (!throws(null) || !throws(5) || !throws("Red") || !throws(new StringBuf()))
		return 6;
	return 42;
}
