// Haxe's Type API on classes and enums held as values (Class<Dynamic>, Enum<Dynamic>): names, the base class, the declared
// field lists in HashLink's order, an enum's cases; any class value widens to Class<Dynamic>.
class Base {
	public var a = 1;

	public function new() {}

	public function m():Int
		return 1;
}

class Child extends Base {
	public static var sc = 2;
	public var b = 2;

	override public function m():Int
		return 2;

	public function n():Int
		return 3;

	static function kept():Int
		return 4;
}

enum Color {
	Red;
	Green(v:Int);
	Blue;
}

function nameOf(c:Class<Dynamic>):String
	return Type.getClassName(c);

function main():Int {
	var c:Class<Dynamic> = Child;
	if (nameOf(Child) != "Child")
		return 1;
	if (Type.getSuperClass(c) != (Base:Class<Dynamic>) || Type.getSuperClass(Base) != null)
		return 2;
	if (Type.getInstanceFields(Child).join(",") != "n,b,m,a")
		return 3;
	if (Type.getClassFields(c).join(",") != "sc,kept")
		return 4;
	var e = Color;
	if (Type.getEnumName(e) != "Color" || Type.getEnumConstructs(Color).join(",") != "Red,Green,Blue")
		return 5;
	if ('$e' != "Color" || e.cases().length != 3)
		return 6;
	if (Color.Red == Color.Blue || Type.enumIndex(Color.Blue) != 2)
		return 7;
	return 42;
}
