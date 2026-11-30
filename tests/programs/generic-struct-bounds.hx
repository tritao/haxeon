// A generic struct may bound its type parameters: its one body is typed with them as themselves, so a bound holds inside it
// (interface calls, constructing the struct from them, `==` on an Equatable one), then elaborated to references.
interface Sized {
	function size():Int;
}

class Blob implements Sized {
	public final n:Int;

	public function new(n:Int)
		this.n = n;

	public function size():Int
		return n;
}

struct Pair<T:Sized> {
	public final first:T;
	public final second:T;

	public function new(first:T, second:T) {
		this.first = first;
		this.second = second;
	}

	public function total():Int
		return first.size() + second.size();

	public function larger()
		return first.size() > second.size() ? first : second;

	public function swapped():Pair<T>
		return new Pair(second, first);

	// Inferred: typed in its own unit, which must see the bound too.
	public function flipped()
		return new Pair(second, first);
}

struct Key<T:Equatable> implements Equatable {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function same(other:Key<T>):Bool
		return value == other.value;
}

struct Point implements Equatable {
	public final x:Int;

	public function new(x:Int)
		this.x = x;
}

function main():Int {
	var p = new Pair(new Blob(10), new Blob(30));
	var s = p.swapped();
	var k1 = new Key(new Point(1)), k2 = new Key(new Point(1)), k3 = new Key(new Point(2));
	if (s.first.size() != 30 || p.total() != 40 || p.larger().n != 30 || p.flipped().first.size() != 30)
		return 1;
	if (!k1.same(k2) || k1.same(k3))
		return 2;
	if (k1 != k2 || k1 == k3)
		return 3;
	return 42;
}
