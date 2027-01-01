package compiler.ir.passes.cleanup;

import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.analysis.IrNonNullFacts;

/** Remove receiver checks only when a shared must-analysis proves the receiver non-null. */
class IrReceiverCheckElision {
	/** On a body, in place; whether it changed the body. `scratch` is the caller's, reused across functions. */
	public static function runBody(body:IrBody, scratch:IrPassScratch):Bool {
		if (!body.mayContain(IrOpcode.NullCheck))
			return false;
		var proven = IrNonNullFacts.analyzeBody(body, scratch.bodyGraph.reset(body), scratch.nonNull),
			changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.NullCheck && body.operandCount(row) == 1 && proven.has(row)) {
					body.removeRow(block, row);
					changed = true;
				}
				row = next;
			}
		}
		scratch.nonNull.releaseLargeBuffers();
		return changed;
	}
}
