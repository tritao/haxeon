package compiler.backend.wasm.lower;

import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrBody;
import compiler.ir.model.Ir;
import compiler.backend.wasm.WasmTypes.WasmValueType;

typedef WasmScalarLocal = {
	final typeName:String;
	final fields:Map<String, Int>;
	final declarations:Array<IrObjectField>;
}

/** Mutable Wasm locals for value objects used only as field places, including across exception handlers. */
class WasmScalarLocals {
	final candidates:Map<Int, WasmScalarLocal> = [];

	public function new(body:Null<IrBody>, isValue:IrType->Bool, physicalFields:String->Array<IrObjectField>,
			valueType:IrType->WasmValueType,
			allocate:WasmValueType->Int) {
		if (body == null)
			return;
		var roots:Map<Int, String> = [], valid:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (body.opcode(row) == IrOpcode.ValueInit && isValue(body.valueType(out))) {
					roots.set(out, compiler.ir.model.IrTypeTools.valueObjectName(body.valueType(out)));
					valid.set(out, true);
				}
				row = body.nextRow(row);
			}
		}
		// A root stays a candidate while it is read only as the object of field reads and writes of its own fields: a phi,
		// a call, a terminator or any other row reading it ends that.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				for (index in 0...body.operandCount(row)) {
					var input:Int = body.operand(row, index);
					if (!roots.exists(input))
						continue;
					var allowed = switch opcode {
						case IrOpcode.FieldGet:
							var name = body.symbol(row).name;
							name == compiler.ir.names.IrReceiverCheck.CHECK_FIELD
								|| hasField(physicalFields(roots.get(input)), name);
						case IrOpcode.FieldSet:
							index == 0 && (body.operand(row, 1):Int) != input
								&& hasField(physicalFields(roots.get(input)), body.symbol(row).name);
						default: false;
					};
					if (!allowed)
						valid.set(input, false);
				}
				row = body.nextRow(row);
			}
		}
		// Allocate in source order, not map iteration order, for deterministic output.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out:Int = body.output(row);
				if (body.opcode(row) == IrOpcode.ValueInit && roots.exists(out) && valid.get(out) == true) {
					var name = compiler.ir.model.IrTypeTools.valueObjectName(body.valueType(body.output(row)));
					var fields:Map<String, Int> = [],
						declarations = physicalFields(name);
					for (field in declarations)
						fields.set(field.name, allocate(valueType(field.type)));
					candidates.set(out, {typeName: name, fields: fields, declarations: declarations});
				}
				row = body.nextRow(row);
			}
		}
	}

	static function hasField(fields:Array<IrObjectField>, name:String):Bool {
		for (field in fields)
			if (field.name == name)
				return true;
		return false;
	}

	public function get(value:IrValue):Null<WasmScalarLocal>
		return candidates.get(value.id);

	public function all():Map<Int, WasmScalarLocal>
		return candidates;
}
