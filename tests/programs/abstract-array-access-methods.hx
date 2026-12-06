// An abstract's @:arrayAccess methods read and store its elements, in reads, stores, compound stores and increments, as in Haxe.
class Store {
	public final values:Array<Int> = [];

	public function new() {}
}

abstract Column(Store) {
	public inline function new()
		this = new Store();

	@:arrayAccess
	public inline function get(index:Int):Int
		return index < this.values.length ? this.values[index] : -1;

	/** Stores ten times the value, so a test sees the store went through here; gives the value, as an assignment's. */
	@:arrayAccess
	public function set(index:Int, value:Int):Int {
		while (this.values.length <= index)
			this.values.push(0);
		this.values[index] = value * 10;
		return value;
	}
}

function main():Int {
	var column = new Column();
	column[2] = 4;
	if (column[2] != 40)
		return 1;
	if (column[5] != -1)
		return 2;
	if ((column[1] = 7) != 7)
		return 3;
	column[1] += 3;
	if (column[1] != 730)
		return 4;
	if (column[1]++ != 730 || column[1] != 7310)
		return 5;
	if (column[1]-- != 7310 || column[1] != 73090)
		return 6;
	if (++column[1] != 73091 || column[1] != 730910)
		return 7;
	return 42;
}
