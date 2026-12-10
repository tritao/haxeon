package compiler.ir.passes.scalars;

import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrValueId;

private typedef PendingAreaPhi = {
	final blockId:Int;
	final blockIndex:Int;
	final tempId:Int;
	final typeId:Int;
	final predBlocks:Array<Int>;
	final predVals:Array<Int>;
}

/**
 * Turns HashLink result areas that never leave their function back into values.
 *
 * A call's results come back through a result area (`IrHlFrameStorage.RESULT_AREA`) the caller makes, the callee stores to
 * (`AREA_STORE`) and the caller loads from (`AREA_LOAD`). Once the callee is inlined, all three are in one function, and
 * each constant offset of the area only moves a value from a store to a load. An area used by nothing but its stores and
 * loads, at constant offsets, where every load is covered by stores on all reaching paths (within its block or across
 * predecessor blocks via SSA `Phi` insertion), is removed, and each load becomes the reaching value. A field of the result
 * nothing reads is then an unused value, which the dead value pass removes with what computed it.
 */
@:nullSafety(Strict)
class IrResultAreaPromotion {
	static inline final FAILED = -2;
	static inline final VISITING = -3;

	/** Whether `row` calls the function named `symbol` (an `IrSymbol` id) with `arguments` operands, or any number when -1. */
	static inline function calls(body:IrBody, row:Int, symbol:Int, arguments:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.aux(row) == symbol
			&& (arguments < 0 || body.operandCount(row) == arguments);

	/** On a body, in place; whether it changed the body. */
	public static function runBody(body:IrBody, ?scratch:IrPassScratch):Bool
		return promoteAreas(body, scratch);

	/** The constant `value` is defined as, or null. */
	static function constantInt(body:IrBody, value:IrValueId):Null<Int> {
		var row = body.definingRow(value);
		return row >= 0 && body.opcode(row) == IrOpcode.ConstInt ? body.aux(row) : null;
	}

	/** Result areas that never leave their function, back into values; whether it changed the body. */
	static function promoteAreas(body:IrBody, scratch:Null<IrPassScratch>):Bool {
		if (!body.mayContain(IrOpcode.Call))
			return false;
		var make = IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id,
			store = IrSymbol.of(IrHlFrameStorage.AREA_STORE).id,
			load = IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id;
		// By value id, each area made here: false while it may be promoted, true once it must stay. Most bodies make none.
		var made:Null<Map<Int, Bool>> = null;
		var defBlock:Null<Map<Int, Int>> = null;
		for (block in 0...body.blockCount()) {
			var blockId = body.blockId(block), row = body.firstRow(block);
			while (row >= 0) {
				if (calls(body, row, make, 1)) {
					var m:Map<Int, Bool> = made != null ? made : (made = []);
					var d:Map<Int, Int> = defBlock != null ? defBlock : (defBlock = []);
					var out:Int = body.output(row);
					m.set(out, false);
					d.set(out, blockId);
				}
				row = body.nextRow(row);
			}
		}
		if (made == null || defBlock == null)
			return false;
		var areas:Map<Int, Bool> = made;
		var defBlocks:Map<Int, Int> = defBlock;
		inline function escape(value:IrValueId):Void
			if (areas.exists(value))
				areas.set(value, true);
		var slotTypes:Map<String, Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (calls(body, row, store, 3) || calls(body, row, load, 2)) {
					var area = body.operand(row, 0);
					var offset = constantInt(body, body.operand(row, 1));
					if (offset == null)
						escape(area);
					else if (areas.get(area) == false) {
						var key = (area:Int) + ":" + offset;
						var valueTypeId = body.aux(row) == store
							? body.valueTypeId(body.operand(row, 2))
							: body.valueTypeId(body.output(row));
						var existing = slotTypes.get(key);
						if (existing == null)
							slotTypes.set(key, valueTypeId);
						else if (existing != valueTypeId)
							areas.set(area, true);
					}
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

		// Fast path: forward each block's stores to its loads, by area and offset. Areas with any load not covered by a
		// preceding store in the same block are deferred to multi-block CFG promotion.
		var replacements:Array<Int> = [];
		var needsCfg:Null<Map<Int, Bool>> = null;
		for (block in 0...body.blockCount()) {
			var stored:Map<String, Int> = [];
			var row = body.firstRow(block);
			while (row >= 0) {
				if (calls(body, row, store, 3) || calls(body, row, load, 2)) {
					var area = body.operand(row, 0);
					if (areas.get(area) == false) {
						var key = (area:Int) + ":" + constantInt(body, body.operand(row, 1));
						if (body.aux(row) == store)
							stored.set(key, body.operand(row, 2));
						else if (!stored.exists(key)) {
							if (needsCfg == null)
								needsCfg = [];
							needsCfg.set(area, true);
						} else if (needsCfg == null || !needsCfg.exists(area)) {
							replacements.push(body.output(row));
							replacements.push(stored.get(key) ?? -1);
						}
					}
				}
				row = body.nextRow(row);
			}
		}

		// Filter out partial fast-path replacements for areas that turned out to need CFG promotion.
		if (needsCfg != null) {
			var filtered:Array<Int> = [], i = 0;
			while (i < replacements.length) {
				var loadOut = replacements[i], loadRow = body.definingRow(IrValueId.of(loadOut));
				if (loadRow >= 0 && !needsCfg.exists(body.operand(loadRow, 0))) {
					filtered.push(loadOut);
					filtered.push(replacements[i + 1]);
				}
				i += 2;
			}
			replacements = filtered;

			if (body.blockCount() <= 1) {
				for (area in needsCfg.keys())
					areas.set(area, true);
			} else {
				var graph = scratch != null ? scratch.bodyGraph : new IrBodyGraph();
				graph.reset(body, false);
				for (area in needsCfg.keys()) {
					if (areas.get(area) != false)
						continue;
					if (!promoteAreaAcrossCfg(body, graph, area, defBlocks.get(area) ?? -1, store, load, slotTypes,
						replacements))
						areas.set(area, true);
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

	/**
	 * Attempts to promote `area` across multiple CFG blocks by resolving reaching stores and inserting SSA `Phi`s at
	 * join blocks. Only mutates `body` and `replacements` when every load of `area` succeeds.
	 */
	static function promoteAreaAcrossCfg(body:IrBody, graph:IrBodyGraph, area:Int, defBlockId:Int, store:Int, load:Int,
			slotTypes:Map<String, Int>, replacements:Array<Int>):Bool {
		if (defBlockId < 0 || !graph.isReachable(defBlockId))
			return false;

		// Collect offsets loaded from `area` and verify every load is in a reachable block.
		var offsets:Array<Int> = [];
		var seenOffset:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var blockId = body.blockId(block), row = body.firstRow(block);
			while (row >= 0) {
				if (calls(body, row, load, 2) && (body.operand(row, 0):Int) == area) {
					if (!graph.isReachable(blockId))
						return false;
					var offset = constantInt(body, body.operand(row, 1));
					if (offset == null)
						return false;
					if (!seenOffset.exists(offset)) {
						seenOffset.set(offset, true);
						offsets.push(offset);
					}
				}
				row = body.nextRow(row);
			}
		}

		var allPhis:Array<PendingAreaPhi> = [];
		var allTrivial:Map<Int, Int> = [];
		var areaReplacements:Array<Int> = [];
		var nextTemp = 10;

		function follow(value:Int):Int {
			var cur = value;
			while (cur <= -10) {
				var next = allTrivial.get(cur);
				if (next == null)
					break;
				cur = next;
			}
			return cur;
		}

		for (offset in offsets) {
			var slotTypeEntry = slotTypes.get(area + ":" + offset);
			if (slotTypeEntry == null)
				return false;
			var slotTypeId:Int = slotTypeEntry;

			// Record the last store to `(area, offset)` in each reachable block.
			var exitVal:Map<Int, Int> = [];
			for (blockId in graph.order) {
				var block = graph.indexOf(blockId), row = body.firstRow(block), last = -1;
				while (row >= 0) {
					if (calls(body, row, store, 3) && (body.operand(row, 0):Int) == area
						&& constantInt(body, body.operand(row, 1)) == offset)
						last = body.operand(row, 2);
					row = body.nextRow(row);
				}
				if (last >= 0)
					exitVal.set(blockId, last);
			}

			var entryVal:Map<Int, Int> = [];
			function resolveAtEntry(blockId:Int):Int {
				var known = entryVal.get(blockId);
				if (known != null)
					return follow(known);
				if (blockId == defBlockId)
					return FAILED;
				var blockIndex = graph.indexOf(blockId), first = body.firstRow(blockIndex);
				if (first >= 0 && body.opcode(first) == IrOpcode.Catch)
					return FAILED;
				var predCount = graph.predecessorCount(blockId);
				if (predCount == 0)
					return FAILED;
				if (predCount == 1) {
					entryVal.set(blockId, VISITING);
					var pred = graph.predecessor(blockId, 0);
					var stored = exitVal.get(pred);
					var v = stored != null ? stored : resolveAtEntry(pred);
					if (v == FAILED || v == VISITING) {
						entryVal.set(blockId, FAILED);
						return FAILED;
					}
					entryVal.set(blockId, v);
					return v;
				}
				var tempId = -(nextTemp++);
				entryVal.set(blockId, tempId);
				var predBlocks:Array<Int> = [], predVals:Array<Int> = [];
				for (i in 0...predCount) {
					var pred = graph.predecessor(blockId, i);
					var stored = exitVal.get(pred);
					var v = stored != null ? stored : resolveAtEntry(pred);
					if (v == FAILED || v == VISITING) {
						entryVal.set(blockId, FAILED);
						return FAILED;
					}
					predBlocks.push(pred);
					predVals.push(v);
				}
				var unique = -1, trivial = true;
				for (v in predVals) {
					var resolved = follow(v);
					if (resolved == tempId)
						continue;
					if (unique == -1)
						unique = resolved;
					else if (unique != resolved) {
						trivial = false;
						break;
					}
				}
				if (trivial) {
					if (unique == -1) {
						entryVal.set(blockId, FAILED);
						return FAILED;
					}
					entryVal.set(blockId, unique);
					allTrivial.set(tempId, unique);
					return unique;
				}
				allPhis.push({
					blockId: blockId,
					blockIndex: blockIndex,
					tempId: tempId,
					typeId: slotTypeId,
					predBlocks: predBlocks,
					predVals: predVals
				});
				return tempId;
			}

			for (blockId in graph.order) {
				var block = graph.indexOf(blockId), row = body.firstRow(block), current = -1;
				while (row >= 0) {
					if (calls(body, row, store, 3) && (body.operand(row, 0):Int) == area
						&& constantInt(body, body.operand(row, 1)) == offset)
						current = body.operand(row, 2);
					else if (calls(body, row, load, 2) && (body.operand(row, 0):Int) == area
						&& constantInt(body, body.operand(row, 1)) == offset) {
						if (current == -1) {
							current = resolveAtEntry(blockId);
							if (current == FAILED)
								return false;
						}
						areaReplacements.push(body.output(row));
						areaReplacements.push(current);
					}
					row = body.nextRow(row);
				}
			}
		}

		// Commit: allocate real value ids for non-trivial phis, insert Phi rows at block tops, and record replacements.
		var tempToReal:Map<Int, Int> = [];
		for (phi in allPhis)
			tempToReal.set(phi.tempId, body.newValue("$hl:area-phi", phi.typeId));
		inline function materialize(value:Int):Int {
			var resolved = follow(value);
			return resolved <= -10 ? (tempToReal.get(resolved) ?? -1) : resolved;
		}
		for (phi in allPhis) {
			var first = body.firstRow(phi.blockIndex),
				where = first >= 0 ? body.position(first) : IrPosition.generated("result-area-promotion");
			body.beginRow();
			for (v in phi.predVals)
				body.pushOperand(IrValueId.of(materialize(v)));
			var start = body.pushInt(phi.predBlocks[0]);
			for (i in 1...phi.predBlocks.length)
				body.pushInt(phi.predBlocks[i]);
			var phiRow = body.endRow(IrOpcode.Phi, IrValueId.of(tempToReal.get(phi.tempId) ?? -1), start, where);
			body.linkBefore(phi.blockIndex, first, phiRow);
		}
		var i = 0;
		while (i < areaReplacements.length) {
			replacements.push(areaReplacements[i]);
			replacements.push(materialize(areaReplacements[i + 1]));
			i += 2;
		}
		return true;
	}
}
