package compiler.ir.tools;

import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrValueId;
import compiler.ir.names.IrReceiverCheck;

/**
 * Diagnostic for calls that build recursive object graphs. An allocation returned by a builder is
 * an escape from that function, but the caller may finish with the entire graph in one block.
 * This only classifies uses. It makes no claim about GC roots, exceptions or region reclamation.
 */
@:nullSafety(Strict)
class IrGraphLifetime {
	final functions:Map<String, IrFunction> = [];
	final builders:Map<String, Bool> = [];

	public function new(program:IrProgram) {
		for (fn in program.functions) {
			functions.set(fn.name, fn);
			if (buildsGraph(fn))
				builders.set(fn.name, true);
		}
	}

	public function isBuilder(name:String):Bool
		return builders.exists(name);

	static function scalar(body:IrBody, value:IrValueId):Bool
		return switch body.valueType(value) {
			case I32, I64, F32, F64, Bool: true;
			default: false;
		};

	/** Every return is a fresh object. Children come from this invocation or a recursive call.
	 * A store into an external receiver, or any other use of a fresh reference, disqualifies it. */
	static function buildsGraph(fn:IrFunction):Bool {
		switch fn.result {
			case Obj(_):
			default: return false;
		}
		var body = fn.encodedBody(), linked = false, returned = false;
		inline function recursive(row:Int):Bool
			return row >= 0 && body.opcode(row) == IrOpcode.Call && body.symbol(row).name == fn.name;
		inline function fresh(row:Int):Bool
			return row >= 0 && (body.opcode(row) == IrOpcode.NewObject || recursive(row));
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.Return:
					if (body.operandCount(row) != 1)
						return false;
					var def = body.definingRow(body.operand(row, 0));
					if (def < 0 || body.opcode(def) != IrOpcode.NewObject)
						return false;
					returned = true;
				case IrOpcode.FieldSet:
					if (!fresh(body.definingRow(body.operand(row, 0))))
						return false;
					var value = body.operand(row, 1);
					if (scalar(body, value))
						continue;
					var def = body.definingRow(value);
					if (recursive(def))
						linked = true;
					else if (def < 0 || body.opcode(def) != IrOpcode.NewObject && body.opcode(def) != IrOpcode.ConstNull)
						return false;
				default:
					for (i in 0...body.operandCount(row))
						if (fresh(body.definingRow(body.operand(row, i))))
							return false;
			}
		return linked && returned;
	}

	/** A child read is another reference into the graph. Follow definitions so block order is immaterial. */
	static function belongs(body:IrBody, value:IrValueId, root:IrValueId):Bool {
		while (value != root) {
			var def = body.definingRow(value);
			if (def < 0 || body.opcode(def) != IrOpcode.FieldGet || scalar(body, value))
				return false;
			value = body.operand(def, 0);
		}
		return true;
	}

	/** Check all reachable (consumer, parameter) pairs, including mutually recursive readers.
	 * A cycle is accepted only after every use in every member has been checked. */
	public function classify(caller:IrFunction, block:Int, root:IrValueId):String {
		var pending = [{fn: caller, value: root}], cursor = 0, crossesBlock = false;
		var seen:Map<String, Map<Int, Bool>> = [];
		while (cursor < pending.length) {
			var item = pending[cursor++], body = item.fn.encodedBody();
			for (b in 0...body.blockCount()) {
				var row = body.firstRow(b);
				while (row >= 0) {
					var op = body.opcode(row), count = body.operandCount(row);
					for (i in 0...count) {
						if (!belongs(body, body.operand(row, i), item.value))
							continue;
						if (cursor == 1 && b != block)
							crossesBlock = true;
						switch op {
							case IrOpcode.FieldGet if (i == 0):
							case IrOpcode.FieldSet if (i == 0 && scalar(body, body.operand(row, 1))):
							case IrOpcode.Equal if (IrArgEscapeSummary.readsOnly(body, row, op, i, count,
								IrReceiverCheck.symbol())):
							case IrOpcode.Call if (body.aux(row) == IrReceiverCheck.symbol() && count == 1):
							case IrOpcode.Call:
								var name = body.symbol(row).name, callee = functions.get(name);
								if (callee == null || i >= callee.encodedBody().argumentCount())
									return "unknown call " + name;
								var args = seen.get(name);
								if (args == null) {
									args = [];
									seen.set(name, args);
								}
								if (!args.exists(i)) {
									args.set(i, true);
									pending.push({fn: callee, value: callee.encodedBody().argument(i)});
								}
							default:
								return op.name() + " in " + item.fn.name;
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		return crossesBlock ? "multiple blocks" : "single block";
	}
}
