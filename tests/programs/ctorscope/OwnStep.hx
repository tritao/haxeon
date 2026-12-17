package ctorscope;

/** `Kept` and `Bare` are types of the package as well: a value here, and a type where only a type can stand. */
enum OwnStep {
	Kept(a:Int, b:Int);
	Bare;
}

class OwnSteps {
	static function made(make:(Int, Int) -> OwnStep):OwnStep
		return make(3, 4);

	static function sum(step:OwnStep):Int
		return switch step {
			case Kept(a, b): a + b;
			case Bare: 1;
		};

	/** 3 + 7 + 1 + 0 + 5. */
	public static function total():Int {
		var kept = Kept(1, 2), bare = Bare;
		return sum(kept) + sum(made(Kept)) + sum(bare) + Kept(0, 0).getIndex() + new Kept(5).size;
	}
}
