// Haxe's `Type.createInstance` and `Type.createEmptyInstance` on a class held as a value (`Class<T>`): named as a value, read
// from an object (`Type.getClass`), passed where nothing names it, or generic. They make what `new` on the class named makes
// from the same arguments, converted from `Dynamic`, a private constructor's included, and throw for a count the constructor
// does not take and for a type that makes no objects. An empty instance runs no constructor: its variables hold their type's
// default.
class Point {
	public static var made = 0;

	public var x:Int;
	public var y:Int;
	public var label:String;

	public function new(x:Int, y:Int, ?label:String) {
		this.x = x;
		this.y = y;
		this.label = label ?? "none";
		made++;
	}
}

/** Takes its constructor from its base, as Haxe's subclasses without a `new` do. */
class Labeled extends Point {
	public function describe():String
		return '$label($x,$y)';
}

class Scaled {
	public var factor:Float;

	public function new(factor:Float = 2.5)
		this.factor = factor;
}

class Box<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;
}

/** Made only through its class, as Haxe's `Type.createInstance` makes a class with a private constructor. */
class Hidden {
	public var made = false;

	function new()
		made = true;
}

interface Shape {}

/** Called with a held class, so nothing at the call names it. */
function make(type:Class<Dynamic>, arguments:Array<Dynamic>):Dynamic
	return runtime.ClassOf.createInstance(type, arguments);

function thrown(make:() -> Dynamic):String {
	try {
		make();
	} catch (error:Exception) {
		return error.message;
	}
	return "";
}

function classOf(value:Dynamic):Null<Class<Dynamic>>
	return cast runtime.ClassOf.classOf(value);

function main():Int {
	var failures = 0;
	var held:Class<Point> = Point;
	var point = runtime.ClassOf.createInstance(held, [1, 2]);
	if (point.x != 1 || point.y != 2 || point.label != "none" || Point.made != 1) failures |= 1;
	var labeled:Point = make(Point, [3, 4, "p"]);
	if (labeled.x != 3 || labeled.label != "p" || classOf(labeled) != Point) failures |= 2;
	// The class read from an object.
	var read = classOf(point);
	if (read == null)
		return 1;
	var copy = runtime.ClassOf.createInstance(read, [5, 6]);
	if (copy.x != 5 || copy.y != 6 || Point.made != 3) failures |= 4;
	// A subclass made by its base's constructor.
	var child:Labeled = make(Labeled, [7, 8, "c"]);
	if (child.describe() != "c(7,8)") failures |= 8;
	// A default argument left out takes its default.
	var scaled:Scaled = make(Scaled, []);
	var given:Scaled = make(Scaled, [4.0]);
	if (scaled.factor != 2.5 || given.factor != 4.0) failures |= 16;
	// A class named where it is called, with arguments not written as an array literal.
	var arguments:Array<Dynamic> = [9, 10];
	if (runtime.ClassOf.createInstance(Point, arguments).y != 10) failures |= 32;
	// A generic class held as a value is made at Dynamic arguments.
	var box:Box<Dynamic> = make(Box, ["boxed"]);
	if (box.value != "boxed") failures |= 64;
	var hidden:Hidden = make(Hidden, []);
	if (!hidden.made) failures |= 16384;

	// An empty instance runs no constructor.
	var before = Point.made;
	var empty = runtime.ClassOf.createEmptyInstance(held);
	if (Point.made != before || empty.x != 0 || empty.label != null || classOf(empty) != Point) failures |= 128;
	var emptyChild:Labeled = runtime.ClassOf.createEmptyInstance(cast Labeled);
	if (emptyChild.y != 0 || !(emptyChild is Labeled)) failures |= 256;
	var emptyBox:Box<Dynamic> = runtime.ClassOf.createEmptyInstance(cast Box);
	if (emptyBox.value != null) failures |= 512;

	// Errors.
	if (thrown(() -> make(Point, [1])) != "Invalid number of arguments for new Point: 1") failures |= 1024;
	if (thrown(() -> make(Point, [1, 2, "a", 4])) != "Invalid number of arguments for new Point: 4") failures |= 2048;
	if (thrown(() -> make(Shape, [])) != "Not a class the program makes objects of") failures |= 4096;
	if (thrown(() -> runtime.ClassOf.createEmptyInstance(Shape)) != "Not a class the program makes objects of")
		failures |= 8192;
	return failures == 0 ? 42 : failures;
}
