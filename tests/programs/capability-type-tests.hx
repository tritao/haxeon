// A type test against a value capability (Equatable, Hashable, Comparable) answers whether the value's type declares it,
// as for any interface, on every target and whether or not the build tests through class ids.
interface Shape extends Equatable {
	function area():Float;
}

struct Circle implements Shape {
	public final radius:Float;

	public function new(radius:Float)
		this.radius = radius;

	public function area():Float
		return radius;
}

struct Point implements Hashable {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

struct Version implements Comparable {
	public final major:Int;

	public function new(major:Int)
		this.major = major;
}

struct Plain {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

class Box {
	public function new() {}
}

function isEquatable(value:Dynamic):Bool
	return value is Equatable;

function isHashable(value:Dynamic):Bool
	return value is Hashable;

function isComparable(value:Dynamic):Bool
	return value is Comparable;

function main():Int {
	var circle:Shape = new Circle(1.0);
	// Through an interface that extends it, and declared directly.
	if (!isEquatable(circle))
		return 1;
	if (!isEquatable((new Point(1):Hashable)) || !isHashable((new Point(1):Hashable)))
		return 2;
	if (!isComparable((new Version(1):Comparable)) || !isEquatable((new Version(1):Comparable)))
		return 3;
	// Neither Hashable nor Comparable follows from Equatable.
	if (isHashable(circle) || isComparable(circle) || isComparable((new Point(1):Hashable)))
		return 4;
	// A class, a plain struct, a number and null declare none.
	var plain:Dynamic = new Plain(1);
	if (isEquatable(new Box()) || isEquatable(plain) || isEquatable(1) || isEquatable(null))
		return 5;
	return 42;
}
