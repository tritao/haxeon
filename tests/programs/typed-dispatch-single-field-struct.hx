// On wasm32, a boxed heap pointer and an unboxed single-i32-field struct both erase to i32.
// Typed interface tables must key entries by IrFunction.copyPath so a scalar-ABI dispatcher
// does not bind to a reference-ABI class entry that stayed reachable through a closure.
struct Tag {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

interface Consumer {
	function accept(tag:Tag):Int;
	function produce():Tag;
}

class Impl implements Consumer {
	final bias:Int;

	public function new(bias:Int)
		this.bias = bias;

	public function accept(tag:Tag):Int
		return tag.value + bias;

	public function produce():Tag
		return new Tag(bias + 7);
}

class Other implements Consumer {
	public function new() {}

	public function accept(tag:Tag):Int
		return tag.value * 2;

	public function produce():Tag
		return new Tag(99);
}

function invoke(c:Consumer, t:Tag):Int {
	var a = c.accept(t);
	var p = c.produce();
	return a + p.value;
}

function main():Int {
	var list:Array<Consumer> = [new Impl(10), new Other()];
	// Keep the reference-ABI entries reachable via interface closures while direct calls use scalar clones.
	var acceptFn:Tag->Int = list[0].accept;
	var produceFn:() -> Tag = list[1].produce;
	if (acceptFn(new Tag(5)) != 15)
		return 1;
	if (produceFn().value != 99)
		return 2;
	if (invoke(list[0], new Tag(1056522452)) != 1056522479)
		return 3;
	if (invoke(list[1], new Tag(123456789)) != 246913677)
		return 4;
	return 42;
}
