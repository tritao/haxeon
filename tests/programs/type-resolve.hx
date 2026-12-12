// Haxe's `Type.resolveClass` and `Type.resolveEnum`, as Haxe's default `-dce std` keeps types: every class, interface and enum
// of the program's own modules is found by its path, a standard library one only when declared `@:keep`, any other name is
// null. A class named only in a string is found and made, as a deserializer or a plugin registry makes it.
class Point {
	public var x:Int;

	public function new(x:Int)
		this.x = x;
}

/** Named nowhere but in a string. */
class Plugin {
	public var name:String;

	public function new(name:String)
		this.name = name;

	public function greet():String
		return 'plugin $name';
}

interface Shape {}

enum Color {
	Red;
	Green(level:Int);
}

/** Named nowhere but in a string. */
enum Mode {
	Fast;
	Slow(factor:Int);
}

function resolved(name:String):Null<Class<Dynamic>>
	return Type.resolveClass(name);

function main():Int {
	var failures = 0;
	if (resolved("Point") != Point || Type.resolveClass("Point") != Point) failures |= 1;
	if (Type.resolveClass("Nope") != null || Type.resolveClass("") != null) failures |= 2;
	// A class is no enum, and an enum no class.
	if (Type.resolveClass("Color") != null || Type.resolveEnum("Point") != null) failures |= 4;
	if (Type.resolveEnum("Color") != Color || Type.resolveEnum("Nope") != null) failures |= 8;
	var shape = Type.resolveClass("Shape");
	if (shape == null || Type.getClassName(shape) != "Shape") failures |= 16;
	// A standard library class not declared `@:keep` is not found, as with Haxe's `-dce std`.
	if (Type.resolveClass("haxe.ds.StringMap") != null) failures |= 32;

	// A class named only in a string, found and made.
	var plugin = Type.resolveClass("Pl" + "ugin");
	if (plugin == null || Type.getClassName(plugin) != "Plugin") return 1;
	var made:Dynamic = Type.createInstance(plugin, ["p"]);
	if (made.greet() != "plugin p" || Type.getClass(made) != plugin) failures |= 64;
	var points = Type.resolveClass("Point");
	if (points == null)
		return 3;
	var point:Point = cast Type.createInstance(points, [3]);
	if (point.x != 3) failures |= 128;

	// An enum named only in a string, found and made.
	var mode = Type.resolveEnum("Mo" + "de");
	if (mode == null || Type.getEnumName(mode) != "Mode") return 2;
	if ('${Type.createEnum(mode, "Slow", [2])}' != "Slow(2)" || '${Type.allEnums(mode)}' != "[Fast]") failures |= 256;
	return failures == 0 ? 42 : failures;
}
