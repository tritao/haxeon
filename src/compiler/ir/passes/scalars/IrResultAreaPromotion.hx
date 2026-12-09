package compiler.ir.passes.scalars;

import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;

/**
 * Turns HashLink result areas that never leave their function back into values.
 *
 * A call's results come back through a result area (`IrHlFrameStorage.RESULT_AREA`) the caller makes, the callee stores to
 * (`AREA_STORE`) and the caller loads from (`AREA_LOAD`). Once the callee is inlined, all three are in one function, and
 * each constant offset of the area only moves a value from a store to a load. An area used by nothing but its stores and
 * loads, at constant offsets, every load following a store to its offset in its block, is removed, and each load becomes
 * the value stored there last. A field of the result nothing reads is then an unused value, which the dead value pass
 * removes with what computed it.
 */
@:nullSafety(Strict)
class IrResultAreaPromotion {
	/** Whether `row` calls the function named `symbol` (an `IrSymbol` id) with `arguments` operands, or any number when -1. */
	static inline function calls(body:IrBody, row:Int, symbol:Int, arguments:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.aux(row) == symbol
			&& (arguments < 0 || body.operandCount(row) == arguments);

	/** On a body, in place; whether it changed the body. */
	public static function runBody(body:IrBody):Bool
		return promoteAreas(body);

	/** The constant `value` is defined as, or null. */
	static function constantInt(body:IrBody, value:IrValueId):Null<Int> {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ConstInt ? body.aux(row) : null;
	}

	/** Result areas that never leave their function, back into values; whether it changed the body. */
	static function promoteAreas(body:IrBody):Bool {
		if (!body.mayContain(IrOpcode.Call))
			return false;
		var make = IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id,
			store = IrSymbol.of(IrHlFrameStorage.AREA_STORE).id,
			load = IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id;
		// By value id, each area made here: false while it may be promoted, true once it must stay. Most bodies make none.
		var made:Null<Map<Int, Bool>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (calls(body, row, make, 1)) {
					if (made == null)
						made = [];
					made.set(body.output(row), false);
				}
				row = body.nextRow(row);
			}
		}
		if (made == null)
			return false;
		var areas:Map<Int, Bool> = made;
		inline function escape(value:IrValueId):Void
			if (areas.exists(value))
				areas.set(value, true);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (calls(body, row, store, 3) || calls(body, row, load, 2)) {
					var area = body.operand(row, 0);
					if (constantInt(body, body.operand(row, 1)) == null)
						escape(area);
					for (index in 1...body.operandCount(row))
						escape(body.operand(row, index));
				} else if (!calls(body, row, make, -1))
					for (index in 0...body.operandCount(row))
						escape(body.operand(row, index));
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			escape(body.bindingValue(index));
		// Forward each block's stores to its loads, by area and offset; a load with nothing stored before it in its block keeps
		// its area.
		var replacements:Array<Int> = [], changed = true;
		while (changed) {
			changed = false;
			replacements.truncate(0);
			for (block in 0...body.blockCount()) {
				var stored:Map<String, Int> = [];
				var row = body.firstRow(block);
				while (row >= 0) {
					if (calls(body, row, store, 3) || calls(body, row, load, 2)) {
						var area = body.operand(row, 0);
						if (areas.get(area) == false) {
							var key = (area:Int) + ":" + constantInt(body, body.operand(row, 1));
							if (body.opcode(row) == IrOpcode.Call && body.aux(row) == store)
								stored.set(key, body.operand(row, 2));
							else if (!stored.exists(key)) {
								areas.set(area, true);
								changed = true;
							} else {
								replacements.push(body.output(row));
								replacements.push(stored.get(key) ?? -1);
							}
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		var promoted = false;
		for (kept in areas)
			if (!kept)
				promoted = true;
		if (!promoted)
			return false;
		var pair = 0;
		while (pair < replacements.length) {
			body.alias(IrValueId.of(replacements[pair]), IrValueId.of(replacements[pair + 1]));
			pair += 2;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				if (calls(body, row, make, -1) && areas.get(body.output(row)) == false
					|| (calls(body, row, store, -1) || calls(body, row, load, -1)) && body.operandCount(row) >= 1
					&& areas.get(body.operand(row, 0)) == false)
					body.removeRow(block, row);
				row = next;
			}
		}
		body.sweepAliases();
		return true;
	}
}
