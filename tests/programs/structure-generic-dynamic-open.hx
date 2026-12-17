// ADR 0040: Dynamic converted to a generic type parameter opens any structure shape instantiated for that parameter.
@:nullSafety(Off)
function fromDynamic<T>(d:Dynamic):T
	return d;

@:nullSafety(Off)
class Box<T> {
	public function new() {}

	public function unpack(d:Dynamic):T
		return d;
}

function kindOf(run:() -> Void):Null<RuntimeErrorKind> {
	try {
		run();
	} catch (error:RuntimeError) {
		return error.kind;
	}
	return null;
}

function main():Int {
	var foreign:Dynamic = {count: "many", name: 7};
	var counted:{count:Int, name:String} = fromDynamic(foreign);
	if (kindOf(() -> {
		var n = counted.count;
		if (n == -999)
			throw "unreachable";
	}) != InvalidCast)
		return 1;
	if (kindOf(() -> {
		var s = counted.name;
		if (s == "unreachable")
			throw "unreachable";
	}) != InvalidCast)
		return 2;
	var box = new Box<{flag:Bool, score:Int}>();
	var partial:Dynamic = {score: 42};
	var unpacked = box.unpack(partial);
	if (unpacked.flag != false || unpacked.score != 42)
		return 3;
	return 42;
}
