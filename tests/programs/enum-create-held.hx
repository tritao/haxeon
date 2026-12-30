// Haxe's `Type.createEnum`, `Type.createEnumIndex` and `Type.allEnums`, and `haxe.EnumTools`' `createByName`, `createByIndex`
// and `createAll`, on an enum held as a value (`Enum<T>`): named as a value, read from a value in `Dynamic` (`Type.getEnum`),
// or generic. They make what the calls make on an enum named where they are written, and throw what those throw.
using runtime.EnumTools;

enum Choice<T> {
	Some(value:T);
	None;
}

enum Color {
	Red;
	Green(level:Int);
	Blue;
	Mix(first:Color, second:Color, label:String);
}

enum Box<T> {
	Full(value:T);
	Empty;
}

/** Only ever reaches `Dynamic`: its enum is read from a value, never named as one. */
enum Shape {
	Dot;
	Circle(radius:Float);
}

/** Called with a held enum, so nothing at the call names it. */
function all(e:Enum<Dynamic>):Array<Dynamic>
	return runtime.EnumOf.allEnums(e);

/** Makes a value of an enum it holds, as a deserializer does. */
function make(e:Enum<Dynamic>, name:String, arguments:Array<Dynamic>):Dynamic
	return runtime.EnumOf.createEnum(e, name, arguments);

function thrown(make:() -> Dynamic):String {
	try {
		make();
	} catch (error:Exception) {
		return error.message;
	}
	return "";
}

function enumOf(value:Dynamic):Null<Enum<Dynamic>>
	return cast runtime.EnumOf.enumOf(value);

function main():Int {
	var failures = 0;
	var held:Enum<Color> = Color;
	if (runtime.EnumOf.allEnums(held).length != 2 || !runtime.EnumOf.enumEq(runtime.EnumOf.allEnums(held)[1], Blue))
		failures |= 1;
	if ('${all(Color)}' != "[Red,Blue]") failures |= 2;
	if (!runtime.EnumOf.enumEq(runtime.EnumOf.createEnumIndex(held, 1, [7]), Green(7))
		|| !runtime.EnumOf.enumEq(runtime.EnumOf.createEnum(held, "Blue"), Blue))
		failures |= 4;
	var mixed = runtime.EnumOf.createEnum(held, "Mix", [Red, Green(2), "m"]);
	switch mixed {
		case Mix(Red, Green(2), "m"):
		default: failures |= 8;
	}
	// The same calls on the enum named where they are written agree.
	if ('${runtime.EnumOf.allEnums(Color)}' != '${all(Color)}'
		|| !runtime.EnumOf.enumEq(runtime.EnumOf.createEnum(Color, "Green", [7]),
		runtime.EnumOf.createEnum(held, "Green", [7])))
		failures |= 16;

	// Errors, as HashLink's `Type` throws them.
	if (thrown(() -> runtime.EnumOf.createEnumIndex(held, 9)) != "Invalid enum index Color.9") failures |= 32;
	if (thrown(() -> runtime.EnumOf.createEnum(held, "Pink")) != "Unknown enum constructor Color.Pink") failures |= 64;
	if (thrown(() -> runtime.EnumOf.createEnum(held, "Green")) != "Constructor Color.Green takes parameters"
		|| thrown(() -> runtime.EnumOf.createEnum(held, "Green", [])) != "Constructor Color.Green takes parameters")
		failures |= 128;
	if (thrown(() -> runtime.EnumOf.createEnumIndex(held, 1, [1, 2]))
		!= "Constructor Color.Green does not takes 2 parameters")
		failures |= 256;

	// `haxe.EnumTools` on the enum named, and on one held.
	if (Color.createAll().length != 2 || !Color.createByName("Red").equals(Red)
		|| !Color.createByIndex(1, [3]).equals(Green(3)))
		failures |= 512;
	if (!held.createAll()[0].equals(Red) || !held.createByName("Green", [1]).equals(Green(1))) failures |= 1024;

	// A generic enum held as a value is made at Dynamic arguments: a value of `Box<Dynamic>`.
	var full:Box<Dynamic> = make(Box, "Full", ["x"]);
	switch full {
		case Full(value) if (value == "x"):
		default: failures |= 2048;
	}
	if (all(Box).length != 1 || runtime.EnumOf.enumIndex(all(Box)[0]) != 1) failures |= 4096;
	// A generic enum of the standard library, held as a value.
	var options:Enum<Dynamic> = Choice;
	if ('${runtime.EnumOf.createEnum(options, "Some", [42])}' != "Some(42)"
		|| '${runtime.EnumOf.createEnumIndex(options, 0, [7])}' != "Some(7)"
		|| '${runtime.EnumOf.allEnums(options)}' != "[None]")
		failures |= 16384;

	// An enum read from a value in `Dynamic`.
	var shape:Dynamic = Circle(2.5);
	var shapes = enumOf(shape);
	if (shapes == null)
		return 1;
	if ('${runtime.EnumOf.allEnums(shapes)}' != "[Dot]"
		|| '${runtime.EnumOf.createEnumIndex(shapes, 1, [1.5])}' != "Circle(1.5)") failures |= 8192;
	return failures == 0 ? 42 : failures;
}
