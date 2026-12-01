// A generic struct that declares Equatable compares by value at every instantiation, statically and through Dynamic.
// Its instantiations share one erased layout, so a Key inside a Key is compared through the type parameter, by the
// erased Key's own equality: the program asks for that even though no source comparison names it.

struct Key<T:Equatable> implements Equatable {
	public final value:T;

	public function new(value:T)
		this.value = value;

	public function same(other:Key<T>):Bool
		return value == other.value;
}

/** Declares its own equality: only `id` counts. */
struct Tagged<T> implements Equatable {
	public final id:Int;
	public final payload:T;

	public function new(id:Int, payload:T) {
		this.id = id;
		this.payload = payload;
	}

	public function equals(other:Tagged<T>):Bool
		return id == other.id;
}

function main():Int {
	if (!new Key(3).same(new Key(3)) || new Key(3).same(new Key(4)))
		return 1;
	if (!(new Key("a") == new Key("a")) || new Key("a") == new Key("b"))
		return 2;
	var a:Dynamic = new Key(5), b:Dynamic = new Key(5), c:Dynamic = new Key(6);
	if (!(a == b) || a == c)
		return 3;
	// The inner keys meet through the erased type parameter.
	if (!new Key(new Key(7)).same(new Key(new Key(7))) || new Key(new Key(7)).same(new Key(new Key(8))))
		return 4;
	if (!(new Tagged(1, "x") == new Tagged(1, "y")) || new Tagged(1, "x") == new Tagged(2, "x"))
		return 5;
	var t:Dynamic = new Tagged(9, 0), u:Dynamic = new Tagged(9, 1);
	if (!(t == u))
		return 6;
	return 42;
}
