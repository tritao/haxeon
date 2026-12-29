// Statics the C backend may name by their value (`CBootConstants`), and ones it must read: initializers run in order, so one
// that reads a later static sees 0, false or what the store before it left.
class Reader {
	public function new() {}

	public function late():Int
		return Statics.late;
}

class Statics {
	// Read before their stores: directly, through an instance method and through a function value.
	public static var beforeDirect:Int = Statics.direct + 1;
	public static var beforeMethod:Int = new Reader().late() + 2;
	public static var beforeClosure:Bool = (() -> Statics.flag)();
	public static var direct:Int = 100;
	public static var late:Int = 7;
	public static var flag:Bool = true;

	// Stored once, before anything reads them.
	public static var modulus:Int = 1 << 31;
	public static var scale:Float = 0.5;
	public static var enabled:Bool = true;

	// Stored again later.
	public static var counter:Int = 5;
}

function remainder(value:Int):Int {
	var result = value % Statics.modulus;
	return result < 0 ? result + Statics.modulus : result;
}

function main():Int {
	if (Statics.beforeDirect != 1 || Statics.beforeMethod != 2 || Statics.beforeClosure)
		return 1;
	if (Statics.direct != 100 || Statics.late != 7 || !Statics.flag)
		return 2;
	if (remainder(12345) != 12345 || remainder(-5) != 2147483643)
		return 3;
	if (!Statics.enabled || Statics.scale * 8.0 != 4.0)
		return 4;
	Statics.counter += 1;
	if (Statics.counter != 6)
		return 5;
	return 42;
}
