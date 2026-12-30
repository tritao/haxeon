// Haxe's `EnumValue` as a type a value has: any enum value converts to it, boxed as for `Dynamic`, so its enum, case and
// arguments are read at run time (`runtime.EnumOf`), and a cast takes it back to
// its enum. It is held in locals, fields, arrays and maps, as `Null<EnumValue>`, and given by a function bounded by
// `T:EnumValue`; `Dynamic` converts to it unchecked, as in Haxe.
enum Color {
	Red;
	Green(level:Int);
	Blue;
}

enum Box<T> {
	Full(value:T);
	Empty;
}

class Holder {
	public var value:EnumValue;

	public function new(value:EnumValue)
		this.value = value;
}

function describe(value:EnumValue):String {
	var e = enumOf(value);
	return '${e != null ? e.name : "null"}.${runtime.EnumOf.enumConstructor(value)}${runtime.EnumOf.enumParameters(value)}';
}

function widen<T:EnumValue>(value:T):EnumValue
	return value;

function enumOf(value:Dynamic):Null<Enum<Dynamic>>
	return cast runtime.EnumOf.enumOf(value);

function main():Int {
	var failures = 0;
	var green:EnumValue = Green(3);
	if (describe(green) != "Color.Green[3]" || runtime.EnumOf.enumIndex(green) != 1) failures |= 1;
	if (green.getName() != "Green" || green.getIndex() != 1 || green.getParameters()[0] != 3) failures |= 2;
	if (!runtime.EnumOf.enumEq(green, Green(3)) || runtime.EnumOf.enumEq(green, Green(4))
		|| !green.equals((Green(3):EnumValue))) failures |= 4;
	if ('$green' != "Green(3)" || !(green is Color)) failures |= 8;
	if (enumOf(green) != (Color:Enum<Dynamic>)) failures |= 16;

	// Held in fields, arrays and maps, and given by a bounded function.
	var all:Array<EnumValue> = [Red, Green(1), Full("x"), widen(Empty)];
	if ([for (value in all) describe(value)].join(" ") != "Color.Red[] Color.Green[1] Box.Full[x] Box.Empty[]")
		failures |= 32;
	var holder = new Holder(Blue);
	holder.value = Full(2);
	var byName:Map<String, EnumValue> = ["red" => Red];
	var red = byName["red"];
	if (describe(holder.value) != "Box.Full[2]" || red == null || describe(red) != "Color.Red[]") failures |= 64;

	// Null, and the way back to the enum.
	var none:Null<EnumValue> = null;
	var maybe:Null<Color> = Blue;
	var some:Null<EnumValue> = maybe;
	if (none != null || some == null || runtime.EnumOf.enumConstructor(some) != "Blue") failures |= 128;
	var back:Color = cast green;
	switch back {
		case Green(level) if (level == 3):
		default: failures |= 256;
	}

	// Through Dynamic: a Dynamic is an EnumValue unchecked, an EnumValue a Dynamic.
	var held:Dynamic = green;
	var again:EnumValue = held;
	if (runtime.EnumOf.enumConstructor(held) != "Green" || describe(again) != "Color.Green[3]") failures |= 512;
	var number:Dynamic = 3;
	if (enumOf(number) != null) failures |= 1024;
	return failures == 0 ? 42 : failures;
}
