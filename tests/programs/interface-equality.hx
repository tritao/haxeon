// Equality through an interface (docs/design/LANGUAGE_ROADMAP.md): values of an interface that extends Equatable are
// equal when they are of one dynamic type and its `==` holds; only structs and enums implement such an interface.
interface Shape extends Equatable {
	function area():Float;
}

struct Circle implements Shape {
	public final radius:Float;

	public function new(radius:Float)
		this.radius = radius;

	public function area():Float
		return 3.0 * radius * radius;
}

struct Square implements Shape {
	public final side:Float;

	public function new(side:Float)
		this.side = side;

	public function area():Float
		return side * side;
}

/** A struct whose synthesized equality compares its interface-typed field by value. */
struct Labelled implements Equatable {
	public final label:String;
	public final shape:Shape;

	public function new(label:String, shape:Shape) {
		this.label = label;
		this.shape = shape;
	}
}

/** Arrays compare by identity with `==`; in a struct's synthesized equality they compare element by element. */
struct Group implements Equatable {
	public final shapes:Array<Shape>;

	public function new(shapes:Array<Shape>)
		this.shapes = shapes;
}

function main():Int {
	var a:Shape = new Circle(1.0), b:Shape = new Circle(1.0), c:Shape = new Circle(2.0), d:Shape = new Square(1.0);
	if (!(a == b) || a != b)
		return 1;
	if (a == c || !(a != c))
		return 2;
	// One radius and one side of 1.0: other dynamic types are never equal.
	if (a == d)
		return 3;
	// A struct value and an interface value, either way round.
	if (!(a == new Circle(1.0)) || !(new Circle(2.0) == c) || new Square(1.0) != d)
		return 4;
	var none:Null<Shape> = null, some:Null<Shape> = new Circle(1.0);
	if (none == a || a == none || !(none == null) || some == null || !(some == a))
		return 5;
	if (new Labelled("x", new Circle(1.0)) != new Labelled("x", new Circle(1.0)))
		return 6;
	if (new Labelled("x", new Circle(1.0)) == new Labelled("x", new Square(1.0)))
		return 7;
	var group = new Group([new Circle(1.0), new Square(2.0)]);
	if (group != new Group([new Circle(1.0), new Square(2.0)])
		|| group == new Group([new Circle(1.0), new Square(3.0)]))
		return 8;
	return 42;
}
