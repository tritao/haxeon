// An optional struct used as an optional interface is boxed when present and null when absent, wherever it is converted.
interface Shape {
	function area():Float;
}

interface Named {
	function name():String;
}

struct Holder {
	public final shape:Shape;

	public function new(shape:Shape)
		this.shape = shape;
}

// Holds an optional one of its own interface, so it converts to it inside its own constructor.
struct Square implements Shape implements Named {
	final side:Float;
	final inner:Null<Holder>;

	public function new(side:Float, ?inner:Shape) {
		this.side = side;
		this.inner = inner == null ? null : new Holder(inner);
	}

	public function area():Float
		return side * side + (inner == null ? 0.0 : inner.shape.area());

	public function name():String
		return "square";
}

struct Plain implements Shape {
	public var side:Float;

	public function new(side:Float)
		this.side = side;

	public function area():Float
		return side;
}

struct Tagged<T> implements Shape {
	public final tag:T;
	public final size:Float;

	public function new(tag:T, size:Float) {
		this.tag = tag;
		this.size = size;
	}

	public function area():Float
		return size;
}

class Disc implements Shape {
	public function new() {}

	public function area():Float
		return 3.0;
}

interface Maker {
	function make(present:Bool):Null<Shape>;
}

class PlainMaker implements Maker {
	public function new() {}

	public function make(present:Bool):Null<Shape>
		return plain(present);
}

var made = 0;

function square(present:Bool):Null<Square>
	return present ? new Square(2.0) : null;

function plain(present:Bool):Null<Plain> {
	made++;
	return present ? new Plain(2.0) : null;
}

function tagged(present:Bool):Null<Tagged<String>>
	return present ? new Tagged<String>("t", 2.0) : null;

function disc(present:Bool):Null<Disc>
	return present ? new Disc() : null;

/** The area, or -1 for none. */
function area(shape:Null<Shape>):Float
	return shape == null ? -1.0 : shape.area();

function viaOptional(?inner:Square):Square
	return new Square(10.0, inner);

function viaOther(?inner:Plain):Square
	return new Square(10.0, inner);

function returned(present:Bool):Null<Shape>
	return square(present);

function generic<T:Shape>(value:Null<T>):Float {
	final shape:Null<Shape> = value;
	return area(shape);
}

/** Every conversion site, for a present value and for null: the first one that is wrong, or 0. */
function sites(present:Bool):Int {
	final four = present ? 4.0 : -1.0, two = present ? 2.0 : -1.0;
	if (area(square(present)) != four || area(plain(present)) != two)
		return 1;
	final local:Null<Shape> = square(present);
	if (area(local) != four || (local == null) == present)
		return 2;
	var assigned:Null<Shape> = new Disc();
	assigned = plain(present);
	if (area(assigned) != two)
		return 3;
	if (area(returned(present)) != four || area(new PlainMaker().make(present)) != two)
		return 4;
	if (generic(square(present)) != four || area(tagged(present)) != two)
		return 5;
	final shapes:Array<Null<Shape>> = [square(present), plain(present)];
	if (area(shapes[0]) != four || area(shapes[1]) != two)
		return 6;
	final record:{shape:Null<Shape>} = {shape: square(present)};
	if (area(record.shape) != four)
		return 7;
	final make:Bool->Null<Square> = square, view:Bool->Null<Shape> = make;
	if (area(view(present)) != four)
		return 8;
	final measure:Null<Shape>->Float = area, narrow:Null<Square>->Float = measure;
	if (narrow(square(present)) != four)
		return 9;
	final unchecked:Null<Shape> = cast square(present);
	if (area(unchecked) != four)
		return 10;
	final named:Null<Named> = square(present);
	if ((named == null ? "none" : named.name()) != (present ? "square" : "none"))
		return 11;
	// A class instance needs no box: it stays the same object.
	final object = disc(present), seen:Null<Shape> = object;
	if (area(seen) != (present ? 3.0 : -1.0) || seen != object)
		return 12;
	return 0;
}

function main():Int {
	final direct:Shape = new Square(2.0);
	if (direct.area() != 4.0 || new Square(10.0, new Square(2.0)).area() != 104.0)
		return 1;
	if (viaOptional(new Square(2.0)).area() != 104.0 || viaOther(new Plain(2.0)).area() != 102.0)
		return 2;
	if (viaOptional().area() != 100.0 || viaOptional(null).area() != 100.0 || viaOther().area() != 100.0)
		return 3;
	final present = sites(true), absent = sites(false);
	if (present != 0)
		return 50 + present;
	if (absent != 0)
		return 70 + absent;
	// The value is made once, and the box holds a copy of it.
	made = 0;
	final once:Null<Shape> = plain(true);
	if (made != 1 || area(once) != 2.0)
		return 4;
	var source:Null<Plain> = new Plain(2.0);
	final kept:Null<Shape> = source, castKept:Null<Shape> = cast source;
	if (source != null)
		source.side = 9.0;
	if (area(kept) != 2.0 || area(source) != 9.0)
		return 5;
	if (area(castKept) != 2.0)
		return 6;
	return 42;
}
