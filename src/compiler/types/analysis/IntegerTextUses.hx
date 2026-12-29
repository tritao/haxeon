package compiler.types.analysis;

import compiler.types.TypedAst.IntegerTextUse;
import compiler.types.TypedAst.TypedFunction;

/** What is left of the `integer-text` lint: it finds nothing, until its fact and the storage for it are removed. */
class IntegerTextUses {
	public static function inFunction(fn:TypedFunction, unit:String, out:Array<IntegerTextUse>):Void {}
}
