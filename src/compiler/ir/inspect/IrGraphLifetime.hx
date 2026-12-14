package compiler.ir.inspect;

import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.ir.IrReceiverCheck;

private enum GraphUse {
	Local(crossesBlock:Bool);
	Blocked(reason:String);
}

/**
 * Diagnostic for fresh graphs and arrays, both local and returned by direct calls. An allocation returned by a builder is
 * an escape from that function, but the caller may finish with the entire graph in one block.
 * This only classifies uses. It makes no claim about GC roots, exceptions or region reclamation.
 */
@:nullSafety(Strict)
class IrGraphLifetime {
	final functions:compiler.ir.pipeline.IrFunctionIndex;
	final builders:Map<String, String> = [];

	public function new(program:IrProgram) {
		functions = new compiler.ir.pipeline.IrFunctionIndex("graph-lifetime", program.functions);
		for (fn in program.functions) {
			if (buildsGraph(fn))
				builders.set(fn.name, "recursive");
			else {
				var kind = returnedCollection(fn);
				if (kind != null)
					builders.set(fn.name, kind);
			}
		}
	}

	public function isBuilder(name:String):Bool
		return builders.exists(name);

	public function siteKind(fn:IrFunction, row:Int):Null<String> {
		var body = fn.encodedBody();
		return switch body.opcode(row) {
			case IrOpcode.Call:
				var name = body.symbol(row).name;
				if (IrReceiverCheck.allocatesArray(name)) "array";
				else if (name == fn.name) null;
				else builders.get(name);
			case IrOpcode.Phi if (linkedNode(body, row) >= 0): "chain";
			default: null;
		};
	}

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

	/** A loop carries the previous head into a field of the new head. The initial head must be null. */
	static function linkedNode(body:IrBody, row:Int):Int {
		if (body.operandCount(row) != 2 || scalar(body, body.output(row)))
			return -1;
		var node = -1;
		for (i in 0...2) {
			var value = body.operand(row, i), def = body.definingRow(value);
			if (def < 0)
				return -1;
			switch body.opcode(def) {
				case IrOpcode.NewObject if (node < 0): node = value;
				case IrOpcode.ConstNull:
				default: return -1;
			}
		}
		if (node >= 0)
			for (store in body.rows())
				if (body.opcode(store) == IrOpcode.FieldSet && body.operand(store, 0) == node
					&& body.operand(store, 1) == body.output(row))
					return node;
		return -1;
	}

	/** Reference arrays can pass through ToDyn and SafeCast immediately after allocation. */
	static function origin(body:IrBody, value:IrValueId):IrValueId {
		var def = body.definingRow(value);
		while (def >= 0 && (body.opcode(def) == IrOpcode.ToDyn || body.opcode(def) == IrOpcode.SafeCast)) {
			value = body.operand(def, 0);
			def = body.definingRow(value);
		}
		return value;
	}

	/** All returns must give the same fresh collection and nothing else may retain it or its elements. */
	function returnedCollection(fn:IrFunction):Null<String> {
		switch fn.result {
			case Array(_), Obj(_):
			default: return null;
		}
		var body = fn.encodedBody(), root = -1;
		for (b in 0...body.blockCount()) {
			var row = body.terminatorRow(b);
			if (row < 0 || body.opcode(row) != IrOpcode.Return)
				continue;
			if (body.operandCount(row) != 1)
				return null;
			var value = origin(body, body.operand(row, 0));
			if (root >= 0 && root != value)
				return null;
			root = value;
		}
		if (root < 0)
			return null;
		var value = IrValueId.of(root), def = body.definingRow(value);
		if (def < 0)
			return null;
		var kind = switch body.opcode(def) {
			case IrOpcode.Call if (IrReceiverCheck.allocatesArray(body.symbol(def).name)): "array";
			case IrOpcode.Phi if (linkedNode(body, def) >= 0): "chain";
			default: return null;
		};
		return switch uses(fn, value, null) {
			case Local(_): kind;
			case Blocked(_): null;
		};
	}

	static function elementIndex(body:IrBody, row:Int):Int {
		return switch body.opcode(row) {
			case IrOpcode.ArraySet: 2;
			case IrOpcode.Call if (body.operandCount(row) == 2 && StringTools.startsWith(body.symbol(row).name,
				"__array_push_")): 1;
			default: -1;
		};
	}

	/** Propagate through loop phis until stable. Even one graph input makes every use of a phi relevant.
	 * Include fresh elements before checking uses, so a separate alias can expose an element before insertion. */
	static function references(body:IrBody, root:IrValueId, node:Int):Map<Int, Bool> {
		var refs:Map<Int, Bool> = [];
		refs.set(root, true);
		if (node >= 0)
			refs.set(node, true);
		var changed = true;
		while (changed) {
			changed = false;
			for (row in body.rows()) {
				var element = elementIndex(body, row);
				if (element >= 0 && origin(body, body.operand(row, 0)) == root) {
					var value = body.operand(row, element), def = body.definingRow(value);
					if (def >= 0 && body.opcode(def) == IrOpcode.NewObject && !refs.exists(value)) {
						refs.set(value, true);
						changed = true;
					}
				}
				var output = body.output(row);
				if (!output.exists() || refs.exists(output))
					continue;
				var inputs = switch body.opcode(row) {
					case IrOpcode.Phi: body.operandCount(row);
					case IrOpcode.FieldGet, IrOpcode.ArrayGet, IrOpcode.ToDyn, IrOpcode.SafeCast: 1;
					default: 0;
				};
				if (inputs == 0 || scalar(body, output))
					continue;
				for (i in 0...inputs)
					if (refs.exists(body.operand(row, i))) {
						refs.set(output, true);
						changed = true;
						break;
					}
			}
		}
		return refs;
	}

	public function classify(caller:IrFunction, block:Int, root:IrValueId):String {
		return switch uses(caller, root, block) {
			case Local(multiple): multiple ? "multiple blocks" : "single block";
			case Blocked(reason): reason;
		};
	}

	/** Check all reachable (consumer, parameter) pairs, including mutually recursive readers.
	 * A cycle is accepted only after every use in every member has been checked. With no caller block,
	 * check a builder whose returns were already verified to give this root. */
	function uses(caller:IrFunction, root:IrValueId, block:Null<Int>):GraphUse {
		var pending = [{fn: caller, value: root}], cursor = 0, crossesBlock = false;
		var seen:Map<String, Map<Int, Bool>> = [];
		while (cursor < pending.length) {
			var item = pending[cursor++], body = item.fn.encodedBody();
			var def = body.definingRow(item.value);
			var node = def >= 0 && body.opcode(def) == IrOpcode.Phi ? linkedNode(body, def) : -1;
			var refs = references(body, item.value, node);
			for (b in 0...body.blockCount()) {
				var row = body.firstRow(b);
				while (row >= 0) {
					var op = body.opcode(row), count = body.operandCount(row);
					for (i in 0...count) {
						if (!refs.exists(body.operand(row, i)))
							continue;
						if (cursor == 1 && block != null && b != block)
							crossesBlock = true;
						switch op {
							case IrOpcode.Return if (block == null && cursor == 1 && origin(body, body.operand(row, i)) == root):
							case IrOpcode.Phi:
							case IrOpcode.ToDyn, IrOpcode.SafeCast if (!scalar(body, body.output(row))):
							case IrOpcode.FieldGet, IrOpcode.ArrayGet, IrOpcode.ArraySize if (i == 0):
							case IrOpcode.FieldSet if (node >= 0 && body.operand(row, 0) == node
								&& body.operand(row, 1) == item.value):
							case IrOpcode.FieldSet if (i == 0 && scalar(body, body.operand(row, 1))):
							case IrOpcode.Equal if (IrArgEscapeSummary.readsOnly(body, row, op, i, count,
								IrReceiverCheck.symbol())):
							case IrOpcode.Call if (body.aux(row) == IrReceiverCheck.symbol() && count == 1):
							case IrOpcode.ArraySet, IrOpcode.Call if (elementIndex(body, row) >= 0):
								var value = body.operand(row, elementIndex(body, row));
								var source = body.definingRow(value);
								if (!scalar(body, value) && !(source >= 0 && body.opcode(source) == IrOpcode.ConstNull)
									&& !(origin(body, body.operand(row, 0)) == item.value && source >= 0
										&& body.opcode(source) == IrOpcode.NewObject))
									return Blocked("reference store in " + item.fn.name);
							case IrOpcode.Call:
								var sym = body.symbol(row), name = sym.name, callee = functions.findSymbol(sym);
								if (callee == null || i >= callee.encodedBody().argumentCount())
									return Blocked("unknown call " + name);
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
								return Blocked(op.name() + " in " + item.fn.name);
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		return Local(crossesBlock);
	}
}
