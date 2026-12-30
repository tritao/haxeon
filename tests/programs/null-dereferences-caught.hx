class NullBox {
	public var value:Int;

	public function new(value:Int)
		this.value = value;

	public function read():Int
		return value;
}

enum NullShape {
	Dot;
	Line(length:Int);
}

/**
 * A dereference of a null receiver throws a catchable error on every target, for each kind of dereference, so a
 * dereference that completed proves its receiver non-null (IrNonNullFacts) and a later one needs no check.
 */
class NullDereferenceProbe {
	static var nothing:Dynamic = null;
	static var sink = 0;

	static function box():NullBox
		return nothing;

	static function ints():Array<Int>
		return nothing;

	static function shape():NullShape
		return nothing;

	static function text():String
		return nothing;

	static function caught(run:() -> Void):Int {
		try {
			run();
		} catch (error:Dynamic) {
			return 1;
		}
		return 0;
	}

	public static function run():Int {
		var mask = 0;
		mask |= caught(() -> sink += box().value) << 0;
		mask |= caught(() -> box().value = 3) << 1;
		mask |= caught(() -> sink += box().read()) << 2;
		mask |= caught(() -> {
			var bound = box().read;
			sink += bound();
		}) << 3;
		mask |= caught(() -> sink += ints()[0]) << 4;
		mask |= caught(() -> ints()[0] = 1) << 5;
		mask |= caught(() -> sink += ints().length) << 6;
		mask |= caught(() -> for (value in ints()) sink += value) << 7;
		mask |= caught(() -> switch shape() {
			case Dot: sink += 1;
			case Line(length): sink += length;
		}) << 8;
		mask |= caught(() -> sink += text().byteLength()) << 9;
		mask |= caught(() -> ints().push(1)) << 10;
		mask |= caught(() -> {
			var target = box();
			var value = target.value;
			target.value = value + 1;
		}) << 11;
		return mask == (1 << 12) - 1 ? 42 : mask;
	}
}

function main():Int
	return NullDereferenceProbe.run();
