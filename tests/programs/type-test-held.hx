// A type test against a type held in a variable gives what `x is T` gives (runtime.TypeTest): each static test here is also
// run through the type as a value, for classes and their bases, interfaces, enums, a generic class, a value class and
// String and the core types, then the exact test and downcast, and the methods of the type values (std.TypeValue). A type
// held only as a value, and a null type, test too.
import std.Int64;

interface Named {}

class Base implements Named {
	public function new() {}
}

class Child extends Base {}

class Lonely {}

class Box<T> {
	public final item:T;

	public function new(item:T)
		this.item = item;
}

@:value
class Span {
	public final start:Int;

	public function new(start:Int)
		this.start = start;
}

enum Color {
	Red;
	Green(level:Int);
}

enum Other {
	Elsewhere;
}

typedef Shape = Base;

function held(value:Dynamic, type:Class<Dynamic>):Bool
	return type.isInstance(value);

function heldEnum(value:Dynamic, type:Enum<Dynamic>):Bool
	return (type:TypeValue<Dynamic>).isInstance(value);

function heldType(value:Dynamic, type:TypeValue<Dynamic>):Bool
	return type.isInstance(value);

function main():Int {
	var values:Array<Dynamic> = [
		new Base(), new Child(), new Box(1), new Box("s"), new Span(3), Red, Green(2), Elsewhere, "text", 5, 2.5, true,
		[1], Int64.make(1, 2), null
	];
	for (value in values) {
		if (held(value, Base) != (value is Base) || held(value, Child) != (value is Child))
			return 1;
		if (held(value, Named) != (value is Named) || held(value, Shape) != (value is Shape))
			return 2;
		if (held(value, Box) != (value is Box) || held(value, Span) != (value is Span))
			return 3;
		if (heldEnum(value, Color) != (value is Color) || heldEnum(value, Other) != (value is Other))
			return 4;
		if (held(value, String) != (value is String) || held(value, Lonely))
			return 5;
		if (heldType(value, Int) != (value is Int) || heldType(value, Float) != (value is Float))
			return 10;
		if (heldType(value, Bool) != (value is Bool) || heldType(value, Array) != (value is Array))
			return 11;
		if (heldType(value, Int64) != (value is Int64) || heldType(value, Int32) != (value is Int))
			return 12;
		if (heldType(value, Child) != (value is Child) || heldType(value, Color) != (value is Color))
			return 13;
	}
	var child:Dynamic = new Child(), base:Class<Dynamic> = Base, childType:Class<Dynamic> = Child;
	if (!held(child, base) || base.isExactInstance(child) || !childType.isExactInstance(child))
		return 6;
	var named:Class<Named> = Named, shape:Class<Base> = Shape;
	if (named.isExactInstance(child) || named.downcast(child) == null || shape.downcast(5) != null)
		return 7;
	var downcast:Null<Base> = shape.downcast(child);
	if (downcast == null)
		return 8;
	var childClass:Class<Child> = Child, integer:TypeValue<Int> = Int;
	if (!childClass.isInstance(child) || !childClass.isExactInstance(child) || childClass.downcast(5) != null)
		return 14;
	var whole:Null<Int> = integer.downcast(7);
	if (whole != 7 || integer.downcast("7") != null || '$integer' != "Int" || integer.name != "Int")
		return 15;
	var none:Null<Class<Dynamic>> = null;
	if (runtime.TypeTest.isInstance(child, cast none))
		return 9;
	return 42;
}
