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
	return resolveClass(name);

function classOf(value:Dynamic):Null<Class<Dynamic>>
	return cast runtime.ClassOf.classOf(value);

function resolveClass(name:String):Null<Class<Dynamic>>
	return cast runtime.ClassOf.resolve(name);

function resolveEnum(name:String):Null<Enum<Dynamic>>
	return cast runtime.EnumOf.resolve(name);

function main():Int {
	var failures = 0;
	if (resolved("Point") != Point || resolveClass("Point") != Point) failures |= 1;
	if (resolveClass("Nope") != null || resolveClass("") != null) failures |= 2;
	// A class is no enum, and an enum no class.
	if (resolveClass("Color") != null || resolveEnum("Point") != null) failures |= 4;
	if (resolveEnum("Color") != Color || resolveEnum("Nope") != null) failures |= 8;
	var shape = resolveClass("Shape");
	if (shape == null || shape.name != "Shape") failures |= 16;
	// A standard library class not declared `@:keep` is not found, as with Haxe's `-dce std`.
	if (resolveClass("haxe.ds.StringMap") != null) failures |= 32;

	// A class named only in a string, found and made.
	var plugin = resolveClass("Pl" + "ugin");
	if (plugin == null || plugin.name != "Plugin") return 1;
	var made:Dynamic = runtime.ClassOf.createInstance(plugin, ["p"]);
	if (made.greet() != "plugin p" || classOf(made) != plugin) failures |= 64;
	var points = resolveClass("Point");
	if (points == null)
		return 3;
	var point:Point = cast runtime.ClassOf.createInstance(points, [3]);
	if (point.x != 3) failures |= 128;

	// An enum named only in a string, found and made.
	var mode = resolveEnum("Mo" + "de");
	if (mode == null || mode.name != "Mode") return 2;
	if ('${runtime.EnumOf.createEnum(mode, "Slow", [2])}' != "Slow(2)"
		|| '${runtime.EnumOf.allEnums(mode)}' != "[Fast]") failures |= 256;
	return failures == 0 ? 42 : failures;
}
