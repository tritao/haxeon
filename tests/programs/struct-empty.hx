// A struct with no fields takes a byte, as in C++: it boxes to an interface and to Dynamic as a value of its own, a struct
// holds one inline, at the offsets the VM and the C backend agree on, and an array holds them, on every target.
private interface Shape {
	function area():Int;
}

private struct Empty implements Shape {
	public function new() {}

	public function area():Int
		return 10;
}

private struct Holder {
	public final inner:Empty;
	public final count:Int;

	public function new(count:Int) {
		inner = Empty();
		this.count = count;
	}
}

function main():Int {
	var shape:Shape = Empty();
	var boxed:Dynamic = Empty();
	var holder = Holder(2);
	var all = [Empty(), holder.inner, Empty()];
	// Read through Dynamic, the field is found at the VM's offset; the C code wrote it at the C struct's.
	var dynamicHolder:Dynamic = holder;
	var count:Int = dynamicHolder.count;
	var total = shape.area() + count + holder.inner.area() + all.length + all[1].area();
	return boxed != null ? total + 7 : 0;
}
