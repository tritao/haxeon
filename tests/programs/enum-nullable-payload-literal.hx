// A literal pattern on a `Null<Int>` or `Null<Float>` payload matches by value, as `==` does, on every target.
enum Plain {
	Has(value:Null<Int>);
}

enum Gen<T> {
	Full(value:T);
}

function nullable(v:Int):Null<Int>
	return v;

function plain(value:Null<Int>):Int
	return switch Has(value) {
		case Has(null): 0;
		case Has(42): 1;
		case Has(_): 2;
	};

function main():Int {
	if (plain(nullable(42)) != 1 || plain(nullable(7)) != 2 || plain(null) != 0)
		return 1;
	final full:Gen<Null<Int>> = Full(nullable(42));
	if (!full.match(Full(42)) || full.match(Full(7)))
		return 2;
	final empty:Gen<Null<Int>> = Full(null);
	if (empty.match(Full(42)) || !empty.match(Full(null)))
		return 3;
	final fraction:Gen<Null<Float>> = Full(1.5);
	if (!fraction.match(Full(1.5)) || fraction.match(Full(2.5)))
		return 4;
	return 42;
}
