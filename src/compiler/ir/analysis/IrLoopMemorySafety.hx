package compiler.ir.analysis;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.semantic.LambdaName;

/** Shared legality checks for moving scalar field accesses across loop boundaries. */
class IrLoopMemorySafety {
	public static function hasMethodReceiver(body:IrBody, objects:Null<IrObjectTable>):Bool {
		var receiverClass = IrNonNullFacts.receiverClass(body);
		return receiverClass != null && objects != null
			&& IrNonNullFacts.isMethodReceiver(body, objects.get(receiverClass));
	}

	/** The id of the only block outside `loop` that enters it, when all it does next is jump to the header; -1 otherwise. */
	public static function preheaderOf(body:IrBody, graph:IrBodyGraph, loops:IrLoopForest, loop:Int):Int {
		var header = loops.header(loop);
		if (header == body.blockId(0))
			return -1;
		var found = -1;
		for (index in 0...graph.predecessorCount(header)) {
			var pred = graph.predecessor(header, index);
			if (!graph.isReachable(pred) || loops.contains(loop, pred))
				continue;
			if (found >= 0)
				return -1;
			found = pred;
		}
		if (found < 0 || !graph.dominates(found, header))
			return -1;
		var term = body.terminatorRow(graph.indexOf(found));
		return term >= 0 && body.opcode(term) == IrOpcode.Jump && body.aux(term) == header ? found : -1;
	}

	public static function carriedType(type:IrType):Bool
		return switch type {
			case I32, I64, F64, Bool: true;
			default: false;
		};

	public static inline function isValueObject(body:IrBody, value:IrValueId, objects:Null<IrObjectTable>):Bool
		return switch body.valueType(value) {
			case Obj(_):
				if (objects == null)
					false;
				else {
					var descriptor = objects.getById(body.valueSymbolId(value));
					descriptor != null && descriptor.isValue;
				}
			default: false;
		};

	/**
	 * Compiler-synthesized closure capture cells (`$cell:...`) are always created via `NewObject` when their binding enters
	 * scope and never hold `null`. Reject synthetic `ConstNull`/`Phi` definitions so hand-crafted IR tests remain conservative.
	 */
	static function isCaptureCell(body:IrBody, value:IrValueId):Bool {
		switch body.valueType(value) {
			case Obj(nameSym):
				if (!nameSym.name().startsWith(LambdaName.CELL_PREFIX))
					return false;
			default:
				return false;
		}
		var def = body.definingRow(value);
		if (def < 0)
			return true;
		return switch body.opcode(def) {
			case IrOpcode.NewObject, IrOpcode.FieldGet: true;
			default: false;
		};
	}

	/**
	 * Whether `value` is guaranteed non-null at the end of block `blockId`, so loading or storing through it there cannot trap
	 * where the original program did not.
	 */
	public static function isProvenNonNullAt(body:IrBody, graph:IrBodyGraph, value:IrValueId, blockId:Int,
			isReceiver:Bool):Bool {
		if (isReceiver && body.argumentCount() > 0 && value == body.argument(0))
			return true;
		if (isCaptureCell(body, value))
			return true;

		var current = value;
		var steps = 0;
		while (steps < 8) {
			steps++;
			var def = body.definingRow(current);
			if (def < 0)
				break;
			switch body.opcode(def) {
				case IrOpcode.NewObject, IrOpcode.NewArray, IrOpcode.ValueInit, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure,
					IrOpcode.ConstString, IrOpcode.MakeEnum, IrOpcode.TypeValue, IrOpcode.TypeDescriptor,
					IrOpcode.StaticDataAddress:
					return true;
				case IrOpcode.Call if (body.symbol(def)
					.hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY | IrSymbol.FLAG_NON_NULL_RETURN)):
					return true;
				case IrOpcode.Upcast, IrOpcode.ExactCast:
					current = body.operand(def, 0);
					if (isReceiver && body.argumentCount() > 0 && current == body.argument(0))
						return true;
				default:
					break;
			}
		}

		var id = blockId;
		while (id >= 0) {
			var blockIdx = graph.indexOf(id);
			var term = body.terminatorRow(blockIdx);
			var row = body.firstRow(blockIdx);
			while (row >= 0 && row != term) {
				var checked = IrNonNullFacts.checkedRow(body, row);
				if (checked.exists() && body.resolve(checked) == value)
					return true;
				row = body.nextRow(row);
			}
			var parent = graph.immediateDominator(id);
			if (parent < 0 || parent == id)
				break;
			if (dominatingBranchProvesNonNull(body, graph, parent, id, value))
				return true;
			id = parent;
		}
		return false;
	}

	static function dominatingBranchProvesNonNull(body:IrBody, graph:IrBodyGraph, guard:Int, target:Int,
			value:IrValueId):Bool {
		var termRow = body.terminatorRow(graph.indexOf(guard));
		if (termRow < 0 || body.opcode(termRow) != IrOpcode.Branch)
			return false;
		var yes = body.successor(termRow, 0), no = body.successor(termRow, 1);
		if (yes == no)
			return false;
		var negated:Bool;
		if (target == yes)
			negated = false;
		else if (target == no)
			negated = true;
		else
			return false;
		for (i in 0...graph.predecessorCount(target)) {
			var pred = graph.predecessor(target, i);
			if (!graph.isReachable(pred))
				continue;
			if (pred != guard && !graph.dominates(target, pred))
				return false;
		}
		var condRow = body.definingRow(body.operand(termRow, 0));
		if (condRow < 0)
			return false;
		var op = body.opcode(condRow);
		if (op == IrOpcode.Equal && negated && body.operandCount(condRow) == 2) {
			var a = body.resolve(body.operand(condRow, 0)), b = body.resolve(body.operand(condRow, 1));
			if (a == value && IrEffectQueries.isConstNull(body, b, true))
				return true;
			if (b == value && IrEffectQueries.isConstNull(body, a, true))
				return true;
		} else if (op == IrOpcode.ExactTypeTest && !negated && body.operandCount(condRow) == 2
			&& body.resolve(body.operand(condRow, 0)) == value) {
			return true;
		}
		return false;
	}
}
