package compiler.ir.passes.cleanup;

import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;

/** Remove unused computations that cannot observe memory, allocate, call, or throw. */
class IrDeadPureValues {
	/** Whether a row with this opcode computes a value without observing memory, allocating, calling or throwing. */
	public static function removableOpcode(opcode:IrOpcode):Bool
		return switch opcode {
			case IrOpcode.ValueInit, IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64,
				IrOpcode.ConstFloat,
				IrOpcode.ConstBool, IrOpcode.ConstNull, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd,
				IrOpcode.BitOr, IrOpcode.BitXor, IrOpcode.ShiftLeft, IrOpcode.ShiftRight,
				IrOpcode.UnsignedShiftRight, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
				IrOpcode.UnsignedToFloat, IrOpcode.IntToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt,
				IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat, IrOpcode.Upcast: true;
			default: false;
		};

	/** Whether a row with this opcode observes nothing and at most allocates what it computes: an unused one is unobservable too. */
	public static function unobservableOpcode(opcode:IrOpcode):Bool
		return opcode == IrOpcode.ConstString || opcode == IrOpcode.ToDyn || removableOpcode(opcode);

	static function removableToDyn(body:IrBody, row:Int):Bool
		return switch body.valueType(body.operand(row, 0)) {
			case Dyn, SharedRef, Virtual(_), Structure(_), Bytes, Array(_), Enum(_), Function(_, _), Nullable(_),
				Obj(_): true;
			default: false;
		};

	/** On a body, in place; whether it removed anything. With `allocations`, unused `unobservableOpcode` rows go as well. */
	public static function runBody(body:IrBody, scratch:IrPassScratch, allocations = false):Bool {
		inline function removable(row:Int):Bool {
			var opcode = body.opcode(row);
			return allocations ? unobservableOpcode(opcode) : (removableOpcode(opcode)
				|| (opcode == IrOpcode.ToDyn && removableToDyn(body, row)));
		}
		var live = scratch.marked, pending = scratch.pendingIds;
		live.clear();
		pending.truncate(0);
		inline function markOperands(row:Int):Void
			for (index in 0...body.operandCount(row)) {
				var value = body.operand(row, index);
				if (live.add(value))
					pending.push(value);
			}
		// Terminators are not removable, so their operands are marked with every other row that stays.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (!removable(row))
					markOperands(row);
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount()) {
			var value = body.bindingValue(index);
			if (live.add(value))
				pending.push(value);
		}
		while (pending.length > 0) {
			var value = IrValueId.of(pending[pending.length - 1]);
			pending.resize(pending.length - 1);
			var definition = (value:Int) < body.valueLimit() ? body.definingRow(value) : -1;
			if (definition >= 0)
				markOperands(definition);
		}
		var removed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), output = body.output(row);
				if (output.exists() && !live.has(output) && removable(row)) {
					body.removeRow(block, row);
					removed = true;
				}
				row = next;
			}
		}
		return removed;
	}
}
