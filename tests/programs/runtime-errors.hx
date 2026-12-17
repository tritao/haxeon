// A failed runtime check throws a `RuntimeError` on every target (ADR 0033), whether the runtime or the compiled code makes it
// (a checked cast, a structure's accessor): a catch of `RuntimeError` or `Exception` sees it
// without wrapping, its `kind` says what the check found, and `catch (e:Dynamic)` binds it, never null.
struct Point {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

class Box {
	public var value:Int;

	public function new(value:Int)
		this.value = value;
}

function kindOf(run:() -> Void):Null<RuntimeErrorKind> {
	try {
		run();
	} catch (error:RuntimeError) {
		return error.kind;
	}
	return null;
}

@:nullSafety(Off)
function main():Int {
	var ints = [1, 2], points = [new Point(1)];
	if (kindOf(() -> ints[2] = 3) != IndexOutOfBounds || kindOf(() -> ints[-1]) != IndexOutOfBounds)
		return 1;
	if (kindOf(() -> points[1] = new Point(2)) != IndexOutOfBounds || kindOf(() -> points[3].x) != IndexOutOfBounds)
		return 2;
	var box:Null<Box> = ints.length > 5 ? new Box(1) : null;
	if (kindOf(() -> box.value = 2) != NullAccess)
		return 3;
	var empty:Array<Int> = [];
	if (kindOf(() -> empty.resize(-1)) != InvalidLength)
		return 4;
	// A Dynamic conversion that does not hold is an invalid cast: to a number, to a Bool, to a String, to a class, read
	// through a structure's field whose value is of another type, or a structure read through null.
	var word:Dynamic = "word", number:Dynamic = 42, record:Dynamic = {count: "many", name: 7};
	if (kindOf(() -> {
		var n:Int = word;
	}) != InvalidCast || kindOf(() -> {
		var b:Bool = word;
	}) != InvalidCast)
		return 7;
	// Null is no failed cast: it reads as false.
	var nothing:Dynamic = ints.length > 5 ? true : null;
	var flag:Bool = nothing;
	if (flag)
		return 11;
	if (kindOf(() -> {
		var t:String = number;
	}) != InvalidCast || kindOf(() -> {
		var b:Box = number;
	}) != InvalidCast)
		return 8;
	var counted:{count:Int, name:String} = record;
	if (kindOf(() -> {
		var n = counted.count;
	}) != InvalidCast || kindOf(() -> {
		var t = counted.name;
	}) != InvalidCast)
		return 9;
	var missing:Null<{count:Int}> = ints.length > 5 ? {count: 1} : null;
	var dynamicMissing:Dynamic = missing;
	var viewed:{count:Int} = dynamicMissing;
	if (kindOf(() -> {
		var n = viewed.count;
	}) != NullAccess)
		return 10;
	// A check the compiled code makes reports the runtime's text too.
	try {
		var n = viewed.count;
	} catch (error:RuntimeError) {
		if (error.message != "Null access")
			return 11;
	}
	// A catch of `Exception` sees the `RuntimeError` itself, and its message is the runtime's text.
	try {
		ints[5] = 1;
	} catch (error:Exception) {
		if (!(error is RuntimeError) || error.message != "Array index out of bounds")
			return 5;
	}
	// A catch of anything binds the error, which code keeping a failure to rethrow later must not read as none.
	var caught:Dynamic = null;
	try {
		ints[5] = 1;
	} catch (error:Dynamic) {
		caught = error;
	}
	if (caught == null || !(caught is RuntimeError) || '$caught' != "Array index out of bounds")
		return 6;
	return 42;
}
