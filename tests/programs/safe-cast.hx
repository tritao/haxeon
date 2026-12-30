// `value as? Type`: the value as the type when it is one at run time, else null. The value is evaluated once.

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
}

class Box<T> {
	public final value:T;

	public function new(value:T)
		this.value = value;
}

struct Point {
	public var x:Int;
}

enum Shape {
	Circle(radius:Int);
	Empty;
}

var evaluated = 0;

function once(value:Any):Any {
	evaluated++;
	return value;
}

function numbers():Bool {
	final whole:Any = 1, fraction:Any = 2.5, text:Any = "hi";
	if ((whole as? Float) != 1.0 || (whole as? Int) != 1 || (fraction as? Float) != 2.5 || (fraction as? Int) != null
		|| (text as? Float) != null)
		return false;
	final wide:Any = Int64.parse("5000000000").unwrap();
	final asWide = wide as? Int64;
	if (asWide == null || asWide / 1000000000 != 5 || (wide as? Int) != null || (whole as? Int64) != (1:Int64))
		return false;
	var byte:UInt8 = 200;
	final boxed:Any = byte;
	if ((boxed as? UInt8) != byte || (boxed as? Int) != 200 || (boxed as? Float) != 200.0 || (whole as? UInt8) != null)
		return false;
	final yes:Any = true, no:Any = false;
	return (yes as? Bool) == true && (no as? Bool) == false && (whole as? Bool) == null;
}

function references():Bool {
	final base:Base = new Child(), plain = new Base(), any:Any = base;
	final child = base as? Child, named = any as? Named;
	if (child == null || child.name() != "child" || named == null || named.name() != "child")
		return false;
	if ((plain as? Child) != null || (plain as? Named) != null || (any as? Shape) != null || (any as? String) != null)
		return false;
	final text:Any = "text";
	if ((text as? String)?.byteLength() != 4 || (text as? Child) != null)
		return false;
	final none:Null<Base> = null, nothing:Null<Any> = null;
	return (none as? Child) == null && (null as? Child) == null && (nothing as? Int) == null
		&& (nothing as? Bool) == null && (nothing as? Point) == null && (nothing as? Shape) == null;
}

function values():Bool {
	var point = new Point(3);
	final held:Any = point, copy = held as? Point;
	if (copy == null)
		return false;
	point.x = 9;
	if (copy.x != 3 || (held as? Shape) != null)
		return false;
	final circle:Any = Circle(7), empty:Any = Empty;
	final radius = switch circle as? Shape {
		case Circle(value): value;
		case Empty: -1;
		case null: -2;
	};
	final box:Any = new Box<Int>(6);
	return radius == 7 && (empty as? Shape) == Empty && (box as? Box)?.value == 6;
}

function precedence(flag:Bool):Bool {
	final value:Any = 5, text:Any = "s", fallback = new Child();
	final kept = value as? Int ?? -1, replaced = text as? Int ?? -1;
	final made = (new Base():Any) as? Child ?? fallback;
	final chosen = flag ? value as? Int : text as? Int;
	return kept == 5 && replaced == -1 && made == fallback && chosen == 5 && (1 + 1 as? Int) == 2;
}

// `as` is a word only after a value and against its `?`.
function names(as:Int, flag:Bool):Bool {
	final is = as + 1;
	return (flag ? as : is) == 40 && (as > 0 ? is : as) == 41 && (as as? Int) == 40;
}

function generic<T>(value:T):Null<Int>
	return value as? Int;

function main():Int {
	if (!numbers())
		return 1;
	if (!references())
		return 2;
	if (!values())
		return 3;
	if (!precedence(true))
		return 4;
	if (!names(40, true))
		return 5;
	if ((once(1) as? Float ?? 0.0) != 1.0 || evaluated != 1)
		return 6;
	if ((once("x") as? Child) != null || (once(new Child()) as? Named)?.name() != "child" || evaluated != 3)
		return 7;
	return generic(4) == 4 && generic("s") == null && generic(1.5) == null ? 42 : 8;
}
