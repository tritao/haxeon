package std.expression;

/** Explicit capabilities. No implicit units, functions, external names or I/O. */
class Context {
	public final units:Map<String, {factor:Float, dimension:String}> = [];
	public final functions:Map<String, Array<Value> -> Result<Value, String>> = [];
	public function new() {}

	/** Keep edits to the host registries from changing a previous evaluator's inputs. */
	internal function snapshot():Context {
		final copy = new Context();
		for (name => unit in units)
			copy.units.set(name, {factor: unit.factor, dimension: unit.dimension});
		for (name => fn in functions) copy.functions.set(name, fn);
		return copy;
	}
}
