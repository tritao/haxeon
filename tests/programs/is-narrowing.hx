// A type test narrows the value it tests, numbers included, in every form a condition takes: an `if`, a guard that leaves,
// `&&` and `||`, a conditional, a loop, a comprehension's filter and a closure made where the test holds. An Int that tested as
// a `Float` reads as a Float, and is still the Int it was where it goes on as a Dynamic.

interface Named {
	function name():String;
}

class Base {
	public function new() {}
}

class Child extends Base implements Named {
	public function new()
		super();

	public function name():String
		return "child";

	public function size():Int
		return 2;
}

struct Point {
	public var x:Int;
}

enum Shape {
	Circle(radius:Int);
	Empty;
}

class Holder {
	public var value:Any;
	public final fixed:Any = 2;
	public var count:Null<Int> = 4;

	public function new(value:Any)
		this.value = value;

	public function bump():Any {
		if (value is Int)
			value++;
		return value;
	}
}

class Generic<T> {
	final value:T;

	public function new(value:T)
		this.value = value;

	public function text():String {
		if (value is Int)
			return "i" + (value + 1);
		if (value is Float)
			return "f" + (value + 0.5);
		if (value is String)
			return value.toUpperCase();
		return value is Bool && value ? "yes" : "-";
	}
}

function half(value:Null<Any>):Float {
	if (value is Float)
		return value / 2;
	return -1.0;
}

function twice(value:Dynamic):Int
	return value is Int ? value * 2 : -1;

function next(value:Any):Int64 {
	if ((value is Int64))
		return value + 1;
	return -1;
}

function byte(value:Any):Int {
	if (!(value is UInt8))
		return -1;
	return value + 1;
}

// A second test still sees the Int, and so does what it is passed to.
function isInt(value:Any):Bool
	return value is Int;

function kinds(value:Any):String {
	if (!(value is Float))
		return "none";
	final made = () -> value is Int;
	final kept = isInt(value);
	return (value is Int ? "int" : "float") + made() + kept;
}

function increments(start:Dynamic):Bool {
	var value = start;
	if (value is Int) {
		value++;
		value += 2;
		final old:Int = value++;
		return old == 4 && value == 5 && isInt(value);
	}
	return false;
}

function numbers():Bool {
	if (half(1) != 0.5 || half(3.0) != 1.5 || half("x") != -1 || half(null) != -1)
		return false;
	if (twice(4) != 8 || twice(2.0) != -1 || next(5) != 6 || next(1.5) != -1)
		return false;
	var small:UInt8 = 200;
	if (byte(small) != 201 || byte(3) != -1)
		return false;
	if (kinds(1) != "inttruetrue" || kinds(1.0) != "floatfalsefalse" || kinds("s") != "none")
		return false;
	return increments(1) && !increments("x");
}

// What a value's own type already says is not lost: a Child that is a Base is a Child, no longer null, and a Null<Int> that is
// a Float an Int.
function childOf(child:Null<Child>):Int {
	if (child is Base)
		return child.size();
	return 0;
}

function present(count:Null<Int>):Int
	return count is Float ? count + 1 : -1;

function references(base:Base, any:Any):Int {
	if (!(base is Child))
		return 0;
	var total = base.size();
	if ((base is Named))
		total += base.name().byteLength();
	if (any is Point)
		total += any.x;
	if (any is Shape)
		total += switch any {
			case Circle(radius): radius;
			case Empty: 100;
		};
	return total;
}

function operators(value:Base):Bool
	return value is Child && value.size() == 2;

function guarded(value:Base):Bool
	return !(value is Child) || value.size() == 2;

function closures(base:Base, any:Any):Float {
	final kept = base, number = any;
	if (kept is Child && number is Float) {
		final inner = () -> {
			final deeper = () -> kept.size() + number / 2;
			return deeper();
		};
		return inner();
	}
	return 0;
}

function comprehensions():Bool {
	final members:Array<Base> = [new Base(), new Child(), new Child()],
		children = [for (member in members) if (member is Child) member],
		parenthesized = [for (member in members) if ((member is Child)) member.size()];
	final typed:Array<Child> = children;
	final values:Array<Any> = [1, "a", 2.5, 3], whole = [for (value in values) if (value is Int) value];
	var sum = 0;
	for (value in whole)
		sum += value;
	final named:Map<String, Any> = ["a" => 1, "b" => "text"],
		counts = [for (key => value in named) if (value is Int) key => value + 1];
	return typed.length == 2 && children[0].size() == 2 && parenthesized.length == 2 && sum == 4
		&& counts["a"] == 2 && !counts.exists("b");
}

function loops(start:Any):Int {
	var value = start, total = 0;
	while (value is Int && total < 5) {
		total += value;
		final following:Any = total > 3 ? ("end":Any) : (value + 1:Any);
		value = following;
	}
	return total;
}

function fields():Bool {
	final holder = new Holder(1);
	var total = 0.0;
	if (holder.value is Int)
		total = holder.value * 5;
	if (holder.fixed is Float)
		total += holder.fixed / 4;
	if (holder.value is Int)
		holder.value++;
	if (holder.count != null)
		holder.count++;
	return total == 5.5 && holder.value == 2 && holder.count == 5 && holder.bump() == 3
		&& new Holder("s").bump() == "s";
}

function generics():Bool
	return new Generic<Int>(1).text() == "i2" && new Generic<Float>(1.25).text() == "f1.75"
		&& new Generic<String>("a").text() == "A" && new Generic<Bool>(true).text() == "yes"
		&& new Generic<Any>(3).text() == "i4" && new Generic<Base>(new Base()).text() == "-";

function main():Int {
	if (!numbers())
		return 1;
	if (childOf(new Child()) != 2 || childOf(null) != 0 || present(3) != 4 || present(null) != -1)
		return 2;
	if (references(new Child(), new Point(4)) != 11 || references(new Child(), Circle(3)) != 10
		|| references(new Base(), Empty) != 0)
		return 3;
	if (!operators(new Child()) || operators(new Base()) || !guarded(new Child()) || !guarded(new Base()))
		return 4;
	if (closures(new Child(), 1) != 2.5 || closures(new Base(), 1) != 0)
		return 5;
	if (!comprehensions())
		return 6;
	if (loops(1) != 6 || loops("x") != 0)
		return 7;
	if (!fields())
		return 8;
	return generics() ? 42 : 9;
}
