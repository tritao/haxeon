package compiler.ir.gen;

import compiler.ir.model.IrBlockId;
import compiler.types.TypedAst.TypedLocal;

/** Active structured-loop targets and the trap depth at their declaration. */
typedef IrLoopContext = {
	final breakBlock:IrBlockId;
	final continueBlock:IrBlockId;
	final breakFlag:TypedLocal;
	final trapDepth:Int;

	/** Set when a `break` of this loop is lowered; a loop that never breaks needs no break flag. */
	var breakUsed:Bool;
}
