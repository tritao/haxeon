// A type test against a type held in a variable gives what `x is T` gives (runtime.TypeTest): each static test here is also
// run through the type as a value, for classes and their bases, interfaces, enums, a generic class, a value class and
// String, then the exact test and downcast. A type held only as a value, and a null type, test too.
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
	return Std.isOfType(value, type);

function heldEnum(value:Dynamic, type:Enum<Dynamic>):Bool
	return Std.isOfType(value, type);

function main():Int {
	var values:Array<Dynamic> = [
		new Base(), new Child(), new Box(1), new Box("s"), new Span(3), Red, Green(2), Elsewhere, "text", 5, null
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
	}
	var child:Dynamic = new Child(), base:Class<Dynamic> = Base, childType:Class<Dynamic> = Child;
	if (!held(child, base) || Std.isExactType(child, base) || !Std.isExactType(child, childType))
		return 6;
	var named:Class<Named> = Named, shape:Class<Base> = Shape;
	if (Std.isExactType(child, named) || Std.downcast(child, named) == null || Std.downcast(5, shape) != null)
		return 7;
	var downcast:Null<Base> = Std.downcast(child, shape);
	if (downcast == null)
		return 8;
	var none:Null<Class<Dynamic>> = null;
	if (Std.isOfType(child, none))
		return 9;
	return 42;
}
