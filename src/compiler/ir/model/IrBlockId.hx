package compiler.ir.model;

/**
 * A block of a function being built, by its id: what `IrBuilder` hands out for a block, to select, jump to and name in a phi
 * input. The rows are the body's, so the handle holds nothing else.
 */
@:nullSafety(Strict)
abstract IrBlockId(Int) {
	inline function new(id:Int)
		this = id;

	public static inline function of(id:Int):IrBlockId
		return new IrBlockId(id);

	/** The block's id, as rows and phi inputs name it. */
	public var id(get, never):Int;

	inline function get_id():Int
		return this;
}
