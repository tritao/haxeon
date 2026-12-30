// `haxe.EnumValueTools` and `haxe.EnumTools` are ordinary stdlib functions: an enum satisfies `T:EnumValue` without declaring it,
// and a function bounded by it reads the case of the enum it is specialized at, as the `Type` functions do.
using runtime.EnumTools;

enum Color {
	Red;
	Green;
	Rgb(r:Int, g:Int, b:Int);
}

enum Box<T> {
	Full(value:T);
	Empty;
}

/** A program's own function over any enum value. */
function describe<T:EnumValue>(value:T):String
	return '${value.getName()}/${value.getIndex()}/${value.getParameters().length}';

function main():Int {
	var failures = 0;
	if (describe(Rgb(1, 2, 3)) != "Rgb/2/3" || describe(Green) != "Green/1/0") failures |= 1;
	if (describe(Full("x")) != "Full/0/1" || describe((Empty:Box<Int>)) != "Empty/1/0") failures |= 2;
	if (!Rgb(1, 2, 3).equals(Rgb(1, 2, 3)) || Full(1).equals(Full(2))) failures |= 4;

	// A held value of a nullable enum type takes the tools too.
	var maybe:Null<Color> = Red;
	if (maybe.getName() != "Red") failures |= 8;

	// Read as a value, the tool is a function with the receiver bound.
	var name = Rgb(0, 0, 0).getName;
	if (name() != "Rgb") failures |= 16;

	// The enum itself, held as `Enum<T>`.
	if (Color.getName() != "Color" || Color.getConstructors().join(",") != "Red,Green,Rgb") failures |= 32;
	var held = Box;
	if (held.getConstructors().length != 2) failures |= 64;

	return failures == 0 ? 42 : failures;
}
