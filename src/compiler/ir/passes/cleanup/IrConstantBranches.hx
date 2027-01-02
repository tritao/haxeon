package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

/**
 * Folds branches whose condition is known before anything walks the program: a Bool constant, a call to a function that
 * only returns a Bool constant (a flag selected by `#if`), or an equality of two known
 * Bools. The branch becomes a jump, the blocks only the other side reached are removed with the phi inputs and debug
 * bindings that named them, and the reachability walks after it never see the calls those blocks made, so a dead branch
 * no longer links its callees (or their imports and runtime needs) into the program.
 *
 * A function is rewritten only when a branch in it folds, on its body; the input functions are never changed. Per function
 * (`IrFunctionPass`): a function's summary is the constant it returns, and the rewrite reads, for each callee a branch
 * condition calls, the constant that callee returns (`CONSTANT`).
 */
class IrConstantBranches extends IrFunctionPass {
	/** The fact of a callee: 1 when it returns true, 0 false, -1 when it is not a constant function. */
	static inline final CONSTANT = 0;

	static inline final NOT_CONSTANT = -1;

	/** The functions whose whole body returns a Bool constant, with that constant (1 for true). */
	var constants:Map<String, Int> = [];

	final scratch:IrPassScratch;

	public function new(scratch:IrPassScratch)
		this.scratch = scratch;

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function usesParallelIndex():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function summarize(fn:IrFunction):Int {
		if (fn.result != Bool)
			return NOT_CONSTANT;
		var body = fn.encodedBody();
		if (body.blockCount() != 1)
			return NOT_CONSTANT;
		var first = body.firstRow(0), last = body.lastRow(0);
		if (first < 0 || body.nextRow(first) != last || body.opcode(first) != IrOpcode.ConstBool
			|| body.opcode(last) != IrOpcode.Return || body.operandCount(last) != 1
			|| body.operand(last, 0) != body.output(first))
			return NOT_CONSTANT;
		return body.aux(first) != 0 ? 1 : 0;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		constants = [];
		for (index in 0...functions.length)
			if (summaries[index] != NOT_CONSTANT)
				constants.set(functions[index].name, summaries[index]);
	}

	override public function fact(kind:Int, key:String):Int {
		var constant = constants.get(key);
		return constant == null ? NOT_CONSTANT : constant;
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return !summariesChanged;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody(), found = false;
		for (block in 0...source.blockCount())
			if (folded(source, block, reader) >= 0)
				found = true;
		if (!found)
			return fn;
		// A folded branch jumps to the side it takes; what that leaves unreachable goes (IrUnreachableBlocks).
		var workerScratch = IrPassScratch.worker();
		var edit = IrBodyEdit.open(source, workerScratch.bodyBuilder),
			body = edit.acquire(workerScratch.bodyBuilder);
		for (block in 0...body.blockCount()) {
			var target = folded(body, block, reader);
			if (target < 0)
				continue;
			var terminator = body.terminatorRow(block);
			body.beginRow();
			var jump = body.endRow(IrOpcode.Jump, IrValueId.of(-1), target, body.position(terminator));
			body.linkAfter(block, terminator, jump);
			body.removeRow(block, terminator);
		}
		IrUnreachableBlocks.removeBody(body, workerScratch);
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function keepsPlaces():Bool
		return true;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	/**
	 * The block id the terminator of `block` (an index) always goes to, or -1 when it is not known. A condition is computed in
	 * the block that branches on it, so each branch looks there for what defines it.
	 */
	static function folded(body:IrBody, block:Int, constants:IrFactReader):Int {
		var terminator = body.terminatorRow(block);
		if (terminator < 0)
			return -1;
		return switch body.opcode(terminator) {
			case IrOpcode.Branch:
				var value = knownValue(body, block, body.operand(terminator, 0), constants, 0);
				value == -1 ? -1 : body.successor(terminator, value == 1 ? 0 : 1);
			case IrOpcode.Switch:
				// A switch on a constant made in its own block goes to the one block that constant selects.
				var defining = definedIn(body, block, body.operand(terminator, 0));
				if (defining < 0 || body.opcode(defining) != IrOpcode.ConstInt)
					-1;
				else {
					var constant = body.aux(defining), cases = body.successorCount(terminator) - 1;
					body.successor(terminator, constant >= 0 && constant < cases ? constant : cases);
				}
			default: -1;
		};
	}

	/** The row of `block` (an index) defining `value`, or -1 when another block or none defines it. */
	static function definedIn(body:IrBody, block:Int, value:IrValueId):Int {
		var defining = body.definingRow(value);
		if (defining < 0)
			return -1;
		var row = body.firstRow(block);
		while (row >= 0) {
			if (row == defining)
				return row;
			row = body.nextRow(row);
		}
		return -1;
	}

	/**
	 * What `value`, defined in `block`, is known to be: 1 for true, 0 for false, -1 when not known. A Bool constant, a call to
	 * a constant function, or an equality of two such values (`!x` as a value is `x == false`).
	 */
	static function knownValue(body:IrBody, block:Int, value:IrValueId, constants:IrFactReader, depth:Int):Int {
		var row = definedIn(body, block, value);
		if (row < 0)
			return -1;
		return switch body.opcode(row) {
			case IrOpcode.ConstBool: body.aux(row) != 0 ? 1 : 0;
			case IrOpcode.Call: constants.read(CONSTANT, body.symbol(row).name);
			case IrOpcode.Equal:
				var left = body.operand(row, 0), right = body.operand(row, 1);
				if (depth > 0 || body.valueType(left) != Bool || body.valueType(right) != Bool)
					-1;
				else {
					var leftValue = knownValue(body, block, left, constants, depth + 1);
					var rightValue = leftValue == -1 ? -1 : knownValue(body, block, right, constants, depth + 1);
					rightValue == -1 ? -1 : (leftValue == rightValue ? 1 : 0);
				}
			default: -1;
		};
	}
}
