// A live Dynamic value survives a collection that runs where a value is boxed outside any call: a Float32 boxed to Dynamic,
// and an iterator read as Dynamic taking an element from number storage. wasm32 parity also runs it collecting at every
// allocation, so a reference no safepoint roots is freed and its block reused at once.

function main():Int {
	var one:Float32 = 1.5, two:Float32 = 2.5;
	var first:Dynamic = one;
	var second:Dynamic = two;
	if ('$first' != "1.5" || '$second' != "2.5")
		return 1;
	var floats:Array<Float> = [1.5, 2.5],
		view:Array<Dynamic> = cast floats;
	return drain(view.iterator(), 9.5) ? 42 : 2;
}

function drain(source:Iterator<Dynamic>, seed:Float):Bool {
	var kept:Dynamic = seed;
	var element:Dynamic = source.next();
	return '$element' == "1.5" && '$kept' == "9.5";
}
