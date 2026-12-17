package ctorscope;

/** Named by `OwnStep` in a `new` alone, where a constructor of its own has the name. */
class Kept {
	public final size:Int;

	public function new(size:Int)
		this.size = size;
}
