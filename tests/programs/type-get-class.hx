// Type.getClass reads an object's class at run time: a subclass through a base reference, one class for every
// specialization of a generic one, the object's class through an interface, and null for null
// and for a value of no class (a number, a string, a structure, a function, a value class's value).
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

function classOf(value:Dynamic):Null<Class<Dynamic>>
	return cast runtime.ClassOf.classOf(value);

function main():Int {
	var b:Base = new Child();
	if (classOf(b) != (Child:Class<Dynamic>))
		return 1;
	if (classOf(new Base()) != (Base:Class<Dynamic>))
		return 2;
	var x:Dynamic = new Box(1), y:Dynamic = new Box("s");
	var xClass = classOf(x);
	if (xClass == null || xClass != classOf(y) || xClass.name != "Box")
		return 3;
	var n:Dynamic = 5;
	if (classOf(n) != null || classOf(null) != null)
		return 4;
	if (classOf("s") != null)
		return 5;
	var bClass = classOf(b);
	if (bClass == null || bClass.superClass != (Base:Class<Dynamic>))
		return 6;
	var named:Named = new Child();
	var held:Dynamic = named;
	if (classOf(named) != (Child:Class<Dynamic>) || classOf(held) != (Child:Class<Dynamic>))
		return 7;
	var structure:Dynamic = {a: 1}, closure:Dynamic = () -> 1, point:Dynamic = new Point(3);
	if (classOf(structure) != null || classOf(closure) != null || classOf(point) != null)
		return 8;
	return 42;
}
