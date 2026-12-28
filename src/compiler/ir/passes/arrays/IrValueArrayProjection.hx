package compiler.ir.passes.arrays;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrEffectQueries;

/** One field of the element, read where the source read it from a copy: `row` becomes a read of lane slot `slot`. */
private typedef ProjectedField = {
	final row:Int;
	final slot:Int;
}

/**
 * Reads of a struct array's element that only take fields of it (`nodes[i].frame.x`) read those fields, on a body edited in place.
 * Reading an element makes a copy of it, every leaf; when nothing but field reads use the copy, and nothing between the copy and
 * the last of them can write the element or run code of the program's, each field may be read from its lane instead, and the copy
 * is only the check that the element is there. Runs after `IrValueArrayPlaceRewrite` has taken the places the program writes
 * through, and before `IrValueArrayElementRewrite` turns the reads left into calls that make the copy.
 */
class IrValueArrayProjection {
	/** Whether `body` changed; `uses` is a table this reuses. */
	public static function rewriteBody(body:IrBody, element:IrType, objects:IrObjectTable,
			helpers:IrValueArraySlotHelpers,
			uses:Array<Int>):Bool {
		switch element {
			case Obj(_):
			// A nullable struct's fields are behind a null test, and an enum's behind its tag.
			default: return false;
		}
		var arrayType = body.typeId(Array(element)),
			elementType = body.typeId(element),
			voidType = body.typeId(Void),
			counted = false,
			changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.ArrayGet
					&& IrValueArrayRows.typed(body, body.operand(row, 0), arrayType)
					&& IrValueArrayRows.typed(body, body.output(row), elementType)) {
					if (!counted) {
						IrValueArrayRows.countUses(body, uses);
						// A named local stays a value of its own, for the debugger to show.
						for (index in 0...body.bindingCount())
							uses[body.bindingValue(index)]++;
						counted = true;
					}
					var fields:Array<ProjectedField> = [], copies:Array<Int> = [];
					if (projects(body, row, objects, helpers, uses, fields, copies)) {
						var array = body.operand(row, 0), index = body.operand(row, 1);
						IrValueArrayRows.call2(body, block, row, body.newValue("$array-element-check", voidType),
							helpers.checker([], false), array, index, body.position(row));
						for (field in fields) {
							IrValueArrayRows.call2(body, block, field.row, body.output(field.row),
								helpers.getter(field.slot), array, index, body.position(field.row));
							if (field.row == following)
								following = body.nextRow(following);
							body.removeRow(block, field.row);
						}
						for (copy in copies) {
							if (copy == following)
								following = body.nextRow(following);
							body.removeRow(block, copy);
						}
						body.removeRow(block, row);
						changed = true;
					}
				}
				row = following;
			}
		}
		return changed;
	}

	/**
	 * Whether every use of the element `read` copies is a read of a leaf field, directly or through struct fields of it, later in
	 * the block with nothing between that may change the element: then `fields` holds those reads, and `copies` the reads of the
	 * struct fields they go through, which nothing uses afterwards.
	 */
	static function projects(body:IrBody, read:Int, objects:IrObjectTable, helpers:IrValueArraySlotHelpers,
			uses:Array<Int>, fields:Array<ProjectedField>, copies:Array<Int>):Bool {
		var values:Array<Int> = [body.output(read)],
			paths:Array<Array<String>> = [[]],
			pending = uses[body.output(read)],
			row = body.nextRow(read);
		while (pending > 0) {
			if (row < 0 || !keepsElements(body, row))
				return false;
			var found = -1;
			for (index in 0...body.operandCount(row)) {
				var at = values.indexOf(body.operand(row, index));
				if (at < 0)
					continue;
				if (body.opcode(row) != IrOpcode.FieldGet)
					return false;
				found = at;
			}
			if (found >= 0) {
				var output = body.output(row), path = paths[found].concat([body.symbol(row).name]);
				pending--;
				if (isStruct(body.valueType(output), objects)) {
					values.push(output);
					paths.push(path);
					copies.push(row);
					pending += uses[output];
				} else {
					var slot = helpers.leafSlot(path, body.valueType(output));
					if (slot < 0)
						return false;
					fields.push({row: row, slot: slot});
				}
			}
			row = body.nextRow(row);
		}
		return fields.length > 0;
	}

	static function isStruct(type:IrType, objects:IrObjectTable):Bool
		return switch type {
			case Obj(sym):
				var object = objects.get(sym.name());
				object != null && object.isValue;
			default: false;
		};

	/** Whether `row` runs no code of the program's and writes no element: an element's fields read the same after it. */
	static function keepsElements(body:IrBody, row:Int):Bool
		return switch body.opcode(row) {
			case IrOpcode.ArraySet, IrOpcode.FieldSet: false;
			// Leaves the block's straight line, with the reads after it unmade.
			case IrOpcode.BeginTry, IrOpcode.EndTry: false;
			case IrOpcode.Call: IrEffectQueries.readsValueArray(body.symbol(row));
			default: IrEffectQueries.keepsArraysNonCall(body, row);
		};
}
