package compiler.ir.passes.objects;

import compiler.ir.IrBody;
import compiler.ir.IrOpcode;

/**
 * Moves an allocation (`NewObject`) that a call separates from its first use down to that use, so that the arguments of a
 * constructor are evaluated before the object is made: `new Node(make(depth), make(depth))` allocates the node after both
 * children. Nothing can see the object between the two places, so only the order of allocations changes.
 *
 * The object is then not live across the calls. A backend that keeps its own roots (wasm32) neither roots it around them nor,
 * the stores into it following its allocation directly, writes a barrier for them.
 *
 * A move stays within the allocation's block. A body with exception handlers is left as it is: a handler entered from a call
 * between the two places may read the object.
 */
class IrAllocationSinking {
	/** Whether `body` has both an allocation and a call that might separate it from its use. */
	public static function mayHaveCandidates(body:IrBody):Bool
		return body.mayContain(IrOpcode.NewObject) && !body.mayContain(IrOpcode.BeginTry)
			&& (body.mayContain(IrOpcode.Call) || body.mayContain(IrOpcode.MethodCall)
			|| body.mayContain(IrOpcode.CallClosure) || body.mayContain(IrOpcode.CNativeCall));

	/**
	 * Sinks the allocations of `body`, which has candidates (`mayHaveCandidates`). The body is asked for, with `editable`, only
	 * when a row moves, and returned then; null when none did.
	 */
	public static function run(body:IrBody, editable:() -> IrBody):Null<IrBody> {
		var edited:Null<IrBody> = null;
		// The allocations of the block not yet used: the value each makes, its row and the calls before it.
		var values:Array<Int> = [], rows:Array<Int> = [], callsBefore:Array<Int> = [];
		for (block in 0...body.blockCount()) {
			values.truncate(0);
			rows.truncate(0);
			callsBefore.truncate(0);
			var calls = 0, row = (edited ?? body).firstRow(block);
			while (row >= 0) {
				var current = edited ?? body;
				var next = current.nextRow(row);
				if (values.length > 0) {
					for (operand in 0...current.operandCount(row)) {
						var value:Int = current.operand(row, operand);
						var pending = values.indexOf(value);
						if (pending < 0)
							continue;
						if (callsBefore[pending] != calls) {
							var target = edited ?? editable();
							edited = target;
							target.removeRow(block, rows[pending]);
							target.linkBefore(block, row, rows[pending]);
							current = target;
						}
						values.splice(pending, 1);
						rows.splice(pending, 1);
						callsBefore.splice(pending, 1);
					}
				}
				switch current.opcode(row) {
					case IrOpcode.NewObject:
						var output:Int = current.output(row);
						values.push(output);
						rows.push(row);
						callsBefore.push(calls);
					case IrOpcode.Call, IrOpcode.MethodCall, IrOpcode.CallClosure, IrOpcode.CNativeCall:
						calls++;
					default:
				}
				row = next;
			}
		}
		return edited;
	}
}
