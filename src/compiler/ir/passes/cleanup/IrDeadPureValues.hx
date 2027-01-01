package compiler.ir.passes.cleanup;

import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrArrayFactory;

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
				IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat, IrOpcode.FloatUnary, IrOpcode.Select, IrOpcode.Upcast:
				true;
			default: false;
		};

	/** Whether a row with this opcode observes nothing and at most allocates what it computes: an unused one is unobservable too. */
	public static function unobservableOpcode(opcode:IrOpcode):Bool
		return opcode == IrOpcode.ConstString || opcode == IrOpcode.ToDyn || removableOpcode(opcode);

	/**
	 * Whether the row does nothing but compute its value: its opcode says so (`unobservableOpcode`), or it makes a new array of a
	 * constant length, which starts as zeros.
	 */
	public static function unobservableRow(body:IrBody, row:Int):Bool {
		var opcode = body.opcode(row);
		return opcode == IrOpcode.Call ? allocatesConstantLength(body, row) : unobservableOpcode(opcode);
	}

	static function allocatesConstantLength(body:IrBody, row:Int):Bool {
		var name = body.symbol(row).name;
		if (name != IrArrayFactory.NAME && !IrReceiverCheck.allocatesArray(name))
			return false;
		var length = body.definingRow(body.operand(row, 0));
		return length >= 0 && body.opcode(length) == IrOpcode.ConstInt && body.aux(length) >= 0;
	}

	static function removableToDyn(body:IrBody, row:Int):Bool
		return switch body.valueType(body.operand(row, 0)) {
			case Dyn, SharedRef, Virtual(_), Structure(_), Bytes, Array(_), Enum(_), Function(_, _), Nullable(_),
				Obj(_): true;
			default: false;
		};

	/** On a body, in place; whether it removed anything. With `allocations`, unused `unobservableRow` rows go as well. */
	public static function runBody(body:IrBody, scratch:IrPassScratch, allocations = false):Bool {
		inline function removable(row:Int):Bool {
			var opcode = body.opcode(row);
			return allocations ? unobservableRow(body, row) : (removableOpcode(opcode)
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
		// Terminators are not removable, so their operands are marked with every other row that stays. So is what such a row makes,
		// used or not: whether a row may go is read here alone, while every row it reads is still there.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (!removable(row)) {
					markOperands(row);
					var output = body.output(row);
					if (output.exists())
						live.add(output);
				}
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
				if (output.exists() && !live.has(output)) {
					body.removeRow(block, row);
					removed = true;
				}
				row = next;
			}
		}
		return removed;
	}
}
