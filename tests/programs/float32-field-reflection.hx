// A Float32 field of a value struct read and written through Dynamic and reflection: it is a Float once it is Dynamic,
// and a number stored into it is rounded to Float32, on every target.
struct Sample {
	public var weight:Float32 = 1.5;
	public var count:Int = 2;

	public function new() {}
}

function main():Int {
	var boxed:Dynamic = new Sample();
	if (Reflect.field(boxed, "weight") != 1.5 || Reflect.field(boxed, "count") != 2 || boxed.weight != 1.5)
		return 1;
	Reflect.setField(boxed, "weight", 2.25);
	if (Reflect.field(boxed, "weight") != 2.25)
		return 2;
	var tenth:Float32 = cast 0.1, widened:Float = cast tenth;
	Reflect.setField(boxed, "weight", 0.1);
	var stored:Float = Reflect.field(boxed, "weight");
	if (stored != widened || stored == 0.1)
		return 3;
	var copy:Sample = boxed;
	if (copy.weight != tenth || copy.count != 2)
		return 4;
	return 42;
}
