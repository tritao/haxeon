package compiler.ir;

import compiler.ir.Ir.IrValue;

/**
 * One `IrValue` for each id, name and type the arguments of a session's functions have. Each form of a function a stage, a walk
 * or the backend keeps has its own argument values, equal to those of the others and, for receivers and common parameters, to
 * other functions': the compiler's own session held 158,000, the most numerous of its IR objects after the functions.
 */
class IrSharedValues {
	/** An argument's id is its position, far below this; a value beyond it is left as it is. */
	static inline final IDS = 256;

	/** By name, by type id and argument id in one number. */
	final values:Map<String, Map<Int, IrValue>> = [];

	public function new() {}

	/** The value equal to `value` met first, else `value`. */
	public function of(value:IrValue):IrValue {
		if (value.id < 0 || value.id >= IDS)
			return value;
		var named = values.get(value.name);
		if (named == null)
			values.set(value.name, named = []);
		var key = IrTypeIds.id(value.type) * IDS + value.id;
		var known = named.get(key);
		if (known != null)
			return known;
		named.set(key, value);
		return value;
	}
}
