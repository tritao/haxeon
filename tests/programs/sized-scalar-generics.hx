// A sized scalar keeps its width through generic code: a type parameter, a generic class's field, and the standard
// library's generic array methods all hold it as it is, so it wraps, rounds and compares at its own width afterwards
// (ADR 0024, decision 3).

class Box<T> {
	public var value:T;

	public function new(value:T)
		this.value = value;
}

function first<T>(values:Array<T>):T
	return values[0];

function same<T>(value:T):T
	return value;

function pair<A, B>(a:A, b:B):{a:A, b:B} return {a: a, b: b};

function main():Int {
	var bytes:Array<UInt8> = [250, 7];
	var held:UInt8 = first(bytes);
	held += 10;
	if (held != 4)
		return 1;
	var big:UInt32 = cast 4000000000.0;
	var through:UInt32 = same(big);
	if (through != big || through <= (cast 2147483648.0:UInt32) || '$through' != "4000000000")
		return 2;
	var single:Float32 = 0.1;
	var box = new Box<Float32>(single);
	var read:Float = box.value;
	if (box.value != single || read == 0.1 || read != (0.1:Float32))
		return 3;
	var wide = new Box<UInt32>(big);
	wide.value += 1;
	if ('${wide.value}' != "4000000001")
		return 4;
	var small:Int8 = -100;
	var both = pair(small, single);
	both.a -= 100;
	if (both.a != 56 || both.b != single)
		return 5;
	var mapped = bytes.map(b -> b + 10);
	var kept:Array<UInt8> = bytes.filter(b -> b > 100);
	if (mapped[0] != 4 || mapped[1] != 17 || kept.length != 1 || kept[0] != 250)
		return 6;
	var words:Array<UInt16> = [65535, 1];
	var summed = Lambda.fold(words, (word, total:Int) -> total + word, 0);
	if (summed != 65536)
		return 7;
	return 42;
}
