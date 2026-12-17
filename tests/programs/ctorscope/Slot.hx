package ctorscope;

enum abstract Slot(Int) to Int {
	var Kept = 3;
}

class Holder<T> {
	public final held:T;

	public function new(held:T)
		this.held = held;
}

/** A field named like a value of the module and a type of the package: it comes before both in an expression, neither in a type. */
class Slots {
	static final Kept:Holder<Null<Kept>> = new Holder<Null<Kept>>(new Kept(5));

	/** 5 + 3. */
	public static function total():Int {
		var kept:Null<Kept> = Kept.held;
		return (kept == null ? 0 : kept.size) + (Slot.Kept:Int);
	}
}
