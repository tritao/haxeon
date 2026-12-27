package compiler.ir.analysis;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;

/**
 * Which values of a body stay local to it: every use only reads or writes through the value, so escape SRoA
 * (`IrEscapeSroa`) can take apart an allocation that reaches them. A function's summary is its `noEscapeArgMask`: bit `k`
 * is set for parameter `k < MAX_ARGUMENTS` that can hold an allocation (an object, enum or array) and does not escape the
 * body. A use is local when it is the receiver of a field, enum or array access (never the value stored), a receiver check,
 * a comparison with null, or a transparent cast (`Upcast`, `ExactCast`) whose result is local in turn. Anything else escapes:
 * a return or throw, a phi or branch, a store into another object, enum, array, global or closure, a conversion to `Dynamic`,
 * and every call. An array element read or written at an index that is not a constant counts as an escape too: escape SRoA
 * keeps such an array whole.
 *
 * A call counts as an escape even when the callee would keep the value to itself: the mask is read where the inliner splices a
 * function into a caller that passes it a fresh allocation (`IrInliner.allocationMaskOf`), and a call left in the spliced form
 * still needs the allocation as an object, so escape SRoA could not remove it there. The form is read after its own callees are
 * inlined into it, so a helper the function calls and inlines is seen through; one it keeps as a call is an escape.
 */
class IrArgEscapeSummary {
	/** Parameters past this many get no bit: the mask is an `Int` and stays positive. */
	public static inline final MAX_ARGUMENTS = 30;

	/** The bits of `body`'s parameters that can hold an allocation and stay local to it (see the class comment). */
	public static function noEscapeArgMask(body:IrBody):Int {
		var count = body.argumentCount() < MAX_ARGUMENTS ? body.argumentCount() : MAX_ARGUMENTS, candidates = 0;
		for (index in 0...count)
			if (holdsAllocation(body.valueType(body.argument(index))))
				candidates |= 1 << index;
		if (candidates == 0)
			return 0;
		var escaped = 0, receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (index in 0...count) {
					var root = rootOf(body, body.operand(row, index));
					if (body.definingRow(root) >= 0 || !escapes(body, row, opcode, index, count, receiverCheck))
						continue;
					var parameter = parameterIndex(body, root);
					if (parameter >= 0 && parameter < MAX_ARGUMENTS)
						escaped |= 1 << parameter;
				}
				row = body.nextRow(row);
			}
		}
		return candidates & ~escaped;
	}

	/**
	 * The bits of `body`'s `Function`-typed parameters (`index < MAX_ARGUMENTS`) that are invoked via `CallClosure`
	 * (as operand 0) and do not escape `body` (any other use is a comparison with `null`). Splicing `body` into a caller
	 * that passes a known closure devirtualizes every such call so the inliner can inline the closure body and eliminate
	 * its closure and environment allocations.
	 */
	public static function invokedClosureArgMask(body:IrBody):Int {
		var count = body.argumentCount() < MAX_ARGUMENTS ? body.argumentCount() : MAX_ARGUMENTS, candidates = 0;
		for (index in 0...count)
			if (body.valueType(body.argument(index)).match(Function(_, _)))
				candidates |= 1 << index;
		if (candidates == 0)
			return 0;
		var invoked = 0, escaped = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), operands = body.operandCount(row);
				for (index in 0...operands) {
					var root = rootOf(body, body.operand(row, index));
					if (body.definingRow(root) >= 0)
						continue;
					var parameter = parameterIndex(body, root);
					if (parameter < 0 || parameter >= MAX_ARGUMENTS || (candidates & (1 << parameter)) == 0)
						continue;
					if (opcode == IrOpcode.CallClosure && index == 0)
						invoked |= 1 << parameter;
					else if (opcode == IrOpcode.Equal && operands == 2
						&& isNull(body, body.operand(row, 1 - index)))
						continue;
					else
						escaped |= 1 << parameter;
				}
				row = body.nextRow(row);
			}
		}
		return invoked & ~escaped;
	}

	/**
	 * The bits of `body`'s parameters that can hold an allocation and that it only reads: every use is the receiver of a
	 * field, tag, payload, length or constant-index read, a receiver check, a comparison with null, or a transparent cast
	 * whose result is only read in turn. A copy of the function that takes the
	 * values it reads in place of such a parameter (`IrFreshArgumentClones`) means the same as the function wherever nothing else
	 * can change the object while the call runs.
	 */
	public static function readOnlyArgMask(body:IrBody):Int
		return onlyReadArgMask(body, false);

	/**
	 * `readOnlyArgMask`'s parameters and those whose other uses pass them on: operands of direct calls (`passesOn`). Such a
	 * parameter is read only when every callee it is passed to only reads it in turn, which the caller of this checks callee by
	 * callee (`IrFreshArgumentClones`, which bounds forwarding depth and handles unchanged arguments of self-calls locally).
	 */
	public static function readOrPassArgMask(body:IrBody):Int
		return onlyReadArgMask(body, true);

	static function onlyReadArgMask(body:IrBody, passing:Bool):Int {
		var count = body.argumentCount() < MAX_ARGUMENTS ? body.argumentCount() : MAX_ARGUMENTS, candidates = 0;
		for (index in 0...count)
			if (holdsAllocation(body.valueType(body.argument(index))))
				candidates |= 1 << index;
		if (candidates == 0)
			return 0;
		var written = 0, receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (index in 0...count) {
					var root = rootOf(body, body.operand(row, index));
					if (body.definingRow(root) >= 0 || readsOnly(body, row, opcode, index, count, receiverCheck)
						|| (passing && passesOn(body, row, opcode, receiverCheck)))
						continue;
					var parameter = parameterIndex(body, root);
					if (parameter >= 0 && parameter < MAX_ARGUMENTS)
						written |= 1 << parameter;
				}
				row = body.nextRow(row);
			}
		}
		return candidates & ~written;
	}

	/**
	 * Whether `row` (of `opcode`) passes its operands on to a function it names: a direct call, whose callee a caller can look up and
	 * copy, unlike a method, closure or native call. Its operands are read only when the callee only reads them.
	 */
	public static inline function passesOn(body:IrBody, row:Int, opcode:IrOpcode, receiverCheck:Int):Bool
		return opcode == IrOpcode.Call && body.aux(row) != receiverCheck;

	/** Whether operand `index` of `row` (of `opcode`, with `count` operands) only reads the value it reads (`readOnlyArgMask`). */
	public static function readsOnly(body:IrBody, row:Int, opcode:IrOpcode, index:Int, count:Int,
			receiverCheck:Int):Bool {
		return switch opcode {
			case IrOpcode.FieldGet, IrOpcode.ArraySize: index == 0;
			case IrOpcode.ArrayGet: index == 0 && count == 2 && constantIndex(body, row) >= 0;
			case IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.Upcast, IrOpcode.ExactCast: count == 1;
			case IrOpcode.Equal: count == 2 && isNull(body, body.operand(row, 1 - index));
			case IrOpcode.Call if (body.aux(row) == receiverCheck): count == 1;
			default: false;
		}
	}

	/** A single return of a new object whose only escape is that return. */
	public static function returnsFreshObject(body:IrBody):Bool {
		switch IrTypeIds.type(body.result) {
			case Obj(_):
			default: return false;
		}
		var exit = -1;
		for (block in 0...body.blockCount()) {
			var row = body.terminatorRow(block);
			if (row < 0 || body.opcode(row) != IrOpcode.Return)
				continue;
			if (exit >= 0)
				return false;
			exit = row;
		}
		if (exit < 0 || body.operandCount(exit) != 1)
			return false;
		var value = body.resolve(body.operand(exit, 0)), def = body.definingRow(value);
		return def >= 0 && body.opcode(def) == IrOpcode.NewObject && staysLocalBut(body, value, exit);
	}

	/** Whether every use of `allocation` other than the indicated call or return stays local. */
	public static function staysLocalBut(body:IrBody, allocation:IrValueId, except:Int):Bool {
		var receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (row != except) {
					var opcode = body.opcode(row), count = body.operandCount(row);
					for (index in 0...count)
						if (rootOf(body, body.operand(row, index)) == allocation
							&& escapes(body, row, opcode, index, count, receiverCheck))
							return false;
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** Whether a value of `type` can be a fresh allocation escape SRoA takes apart: an object, an enum, or an array. */
	static function holdsAllocation(type:IrType):Bool
		return switch type {
			case Obj(_), Enum(_), Array(_): true;
			default: false;
		}

	/** The value `value` is, seen through transparent casts (`Upcast`, `ExactCast`), whose uses are its own. */
	public static function rootOf(body:IrBody, value:IrValueId):IrValueId {
		var current = body.resolve(value);
		while (true) {
			var def = body.definingRow(current);
			if (def < 0 || body.operandCount(def) != 1)
				return current;
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ExactCast:
					current = body.resolve(body.operand(def, 0));
				default:
					return current;
			}
		}
	}

	/** The index of the parameter `value` is, or -1. */
	static function parameterIndex(body:IrBody, value:IrValueId):Int {
		for (index in 0...body.argumentCount())
			if (body.argument(index) == value)
				return index;
		return -1;
	}

	/** Whether operand `index` of `row` (of `opcode`, with `count` operands) lets the value it reads escape. */
	public static function escapes(body:IrBody, row:Int, opcode:IrOpcode, index:Int, count:Int,
			receiverCheck:Int):Bool {
		return switch opcode {
			case IrOpcode.FieldGet, IrOpcode.FieldSet: index != 0;
			case IrOpcode.ArrayGet, IrOpcode.ArraySet: index != 0 || count < 2 || constantIndex(body, row) < 0;
			case IrOpcode.EnumIndex, IrOpcode.EnumField, IrOpcode.ArraySize: index != 0 || count != 1;
			case IrOpcode.Upcast, IrOpcode.ExactCast: count != 1;
			case IrOpcode.Equal: count != 2 || !isNull(body, body.operand(row, 1 - index));
			case IrOpcode.Call if (body.aux(row) == receiverCheck): count != 1;
			default: true;
		}
	}

	/** The constant index of the array access at `row`, or -1 when it is not a constant. */
	public static function constantIndex(body:IrBody, row:Int):Int {
		var def = body.definingRow(body.resolve(body.operand(row, 1)));
		return def >= 0 && body.opcode(def) == IrOpcode.ConstInt && body.aux(def) >= 0 ? body.aux(def) : -1;
	}

	/**
	 * Whether `form`'s uses of its parameter `index`, which stays local to it (`noEscapeArgMask`), fit `allocation`, the fresh
	 * allocation of `body` a call passes for it (`freshAllocation`): an enum's payload is read only for the constructor it was
	 * made with, an array's elements only within its length. Escape SRoA keeps an allocation whole otherwise.
	 */
	public static function fitsUses(form:IrBody, index:Int, body:IrBody, allocation:IrValueId):Bool {
		var def = body.definingRow(allocation), tag = -1, length = -1;
		switch body.opcode(def) {
			case IrOpcode.MakeEnum:
				tag = body.auxInt(def, 1);
			case IrOpcode.Call:
				length = body.aux(body.definingRow(body.resolve(body.operand(def, 0))));
			default:
				return true;
		}
		var parameter = form.argument(index);
		for (block in 0...form.blockCount()) {
			var row = form.firstRow(block);
			while (row >= 0) {
				switch form.opcode(row) {
					case IrOpcode.EnumField if (tag >= 0 && form.resolve(form.operand(row, 0)) == parameter):
						if (form.auxInt(row, 0) != tag)
							return false;
					case IrOpcode.ArrayGet, IrOpcode.ArraySet if (length >= 0
						&& form.resolve(form.operand(row, 0)) == parameter):
						if (constantIndex(form, row) >= length)
							return false;
					default:
				}
				row = form.nextRow(row);
			}
		}
		return true;
	}

	static function isNull(body:IrBody, value:IrValueId):Bool {
		var def = body.definingRow(body.resolve(value));
		return def >= 0 && body.opcode(def) == IrOpcode.ConstNull;
	}

	/**
	 * The allocation `value`, an operand of a call in `body`, was made by, seen through transparent casts, when it is one escape
	 * SRoA takes apart: a `NewObject`, a `MakeEnum`, or an `__array_alloc_*` call of a constant length up to `maxArrayLength`.
	 * Otherwise a value that does not exist (`IrValueId.exists`).
	 */
	public static function freshAllocation(body:IrBody, value:IrValueId, maxArrayLength:Int):IrValueId {
		var current = body.resolve(value);
		while (true) {
			var def = body.definingRow(current);
			if (def < 0)
				return IrValueId.of(-1);
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ExactCast if (body.operandCount(def) == 1):
					current = body.resolve(body.operand(def, 0));
				case IrOpcode.NewObject, IrOpcode.MakeEnum:
					return current;
				case IrOpcode.Call if (body.operandCount(def) >= 1
					&& IrSymbol.at(body.aux(def)).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)):
					var length = body.definingRow(body.resolve(body.operand(def, 0)));
					return (length >= 0 && body.opcode(length) == IrOpcode.ConstInt && body.aux(length) >= 0
						&& body.aux(length) <= maxArrayLength) ? current : IrValueId.of(-1);
				default:
					return IrValueId.of(-1);
			}
		}
	}
}
