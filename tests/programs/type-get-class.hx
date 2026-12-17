// Type.getClass reads an object's class at run time: a subclass through a base reference, one class for every
// specialization of a generic one, the object's class through an interface, String for a string, and null for null
// and for a value of no class (a number, a structure, a function, a value class's value).
interface Named {
	function name():String;
}

class Base implements Named {
	public function name():String
		return "base";

	public function new() {}
}

class Child extends Base {}

@:value
class Point {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

class Box<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;
}

function main():Int {
	var b:Base = new Child();
	if (Type.getClass(b) != (Child:Class<Dynamic>))
		return 1;
	if (Type.getClass(new Base()) != (Base:Class<Dynamic>))
		return 2;
	var x:Dynamic = new Box(1), y:Dynamic = new Box("s");
	var xClass = Type.getClass(x);
	if (xClass == null || xClass != Type.getClass(y) || Type.getClassName(xClass) != "Box")
		return 3;
	var n:Dynamic = 5;
	if (Type.getClass(n) != null || Type.getClass(null) != null)
		return 4;
	if (Type.getClass("s") != (String:Class<Dynamic>))
		return 5;
	var bClass = Type.getClass(b);
	if (bClass == null || Type.getSuperClass(bClass) != (Base:Class<Dynamic>))
		return 6;
	var named:Named = new Child();
	var held:Dynamic = named;
	if (Type.getClass(named) != (Child:Class<Dynamic>) || Type.getClass(held) != (Child:Class<Dynamic>))
		return 7;
	var structure:Dynamic = {a: 1}, closure:Dynamic = () -> 1, point:Dynamic = new Point(3);
	if (Type.getClass(structure) != null || Type.getClass(closure) != null || Type.getClass(point) != null)
		return 8;
	return 42;
}
