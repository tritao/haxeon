package compiler.ir.passes.scalars;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPosition;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.scalars.IrEscapeSroa.IrBodyEscapeSroa;

/**
 * Conditional publication sinking and SSA scalar-replacement rewrite helpers for `IrBodyEscapeSroa`:
 * moving single-edge escaping `NewObject` allocations into their publishing arm, and replacing
 * verified `NewObject`, fixed-size `__array_alloc_*`, and `MakeEnum` allocations.
 */
@:allow(compiler.ir.passes.scalars.IrEscapeSroa)
@:allow(compiler.ir.passes.scalars.IrBodyEscapeSroa)
class IrEscapeSroaRewrite {
	/**
	 * A fresh, initialized object published on just one edge of a branch. Account for
	 * every operand, including phis and terminators, before moving its definition.
	 * A single-entry arm executes at most once per visit to the allocating block.
	 */
	static function conditionalAllocation(s:IrBodyEscapeSroa, apply:Bool):Bool {
		if (!s.maySink)
			return false;
		var body = s.requireBody();
		// Bound repeated walks of overlapping dominator subtrees and the extra inputs of wide joins.
		s.sinkBudget = 4 * (body.valueLimit() + body.blockCount());
		for (c in 0...s.candValues.length) {
			if (s.candKinds[c] != IrBodyEscapeSroa.KIND_OBJECT || s.candStates[c] != IrBodyEscapeSroa.STATE_ESCAPED
				|| s.candHasCastAlias[c])
				continue;
			var home = s.candBlocks[c], branch = body.terminatorRow(home);
			if (branch < 0 || body.opcode(branch) != IrOpcode.Branch)
				continue;
			var object = IrValueId.of(s.candValues[c]), allocation = s.candRows[c];
			var localUses = initializerUses(s, c, object, allocation, branch);
			if (localUses < 0)
				continue;
			var graph = s.prepareGraph(), homeId = body.blockId(home);
			if (!graph.isReachable(homeId) || graph.successorCount(homeId) != 2)
				continue;
			for (edge in 0...2) {
				var arm = graph.successor(homeId, edge), other = graph.successor(homeId, 1 - edge);
				if (arm == other || arm == homeId || other == homeId || graph.indexOf(arm) == 0
					|| graph.predecessorCount(arm) != 1)
					continue;
				var uses = publishingArmUses(s, arm, object, s.candUses[c] - localUses);
				if (uses == 0)
					continue;
				var remaining = s.candUses[c] - localUses - uses;
				var bypass = graph.indexOf(other), exit = -1;
				if (remaining > 0) {
					// Only forward reads at the start of the other successor. At a join
					// the publication may have mutated the object, so read it again on
					// that edge, after all calls and before the unconditional jump.
					if (bypass == 0)
						continue;
					var inputs = graph.predecessorCount(other);
					if (inputs > 1) {
						if (inputs > 2) {
							// Several guards can jump straight to the same join. Moving past them
							// is safe only if the deeper arm still accounts for every arm use.
							arm = guardedArm(s, arm, other, inputs - 2);
							if (arm < 0 || publishingArmUses(s, arm, object, uses) != uses)
								continue;
						}
						// The guards account for all but one edge. The publishing region
						// must end in an unconditional jump so its reload runs only there.
						for (i in 0...inputs) {
							var from = graph.predecessor(other, i), block = graph.indexOf(from);
							if (body.opcode(body.terminatorRow(block)) == IrOpcode.Jump && s.dominates(arm, from)) {
								exit = block;
								break;
							}
						}
						if (exit < 0)
							continue;
					}
					var row = afterPhis(s, bypass);
					while (row >= 0 && body.opcode(row) == IrOpcode.FieldGet
						&& body.resolve(body.operand(row, 0)) == object) {
						var field = s.fieldIndex(body.aux(row));
						if (field < 0 || s.currentVal[field] < 0
							|| body.valueTypeId(body.output(row))
							!= body.valueTypeId(IrValueId.of(s.currentVal[field])))
							break;
						// Each forwarded field needs one extra phi input per additional guard.
						if (inputs > 2) {
							s.sinkBudget -= inputs - 2;
							if (s.sinkBudget < 0)
								break;
						}
						remaining--;
						row = body.nextRow(row);
					}
				}
				if (remaining != 0)
					continue;
				if (apply) {
					var target = graph.indexOf(arm);
					sinkObject(s, home, allocation, target, afterPhis(s, target), bypass, exit);
					s.pruneBindingsFor(object, -1);
				}
				return true;
			}
		}
		return false;
	}

	/**
	 * Check reads against the stores reaching them. A specialized call stays in place and takes scalar values.
	 * Any remaining object operand of the call fails the total use count, even for a partially specialized call.
	 */
	static function initializerUses(s:IrBodyEscapeSroa, c:Int, object:IrValueId, allocation:Int, branch:Int):Int {
		var body = s.requireBody(), row = body.nextRow(allocation), uses = 0;
		while (row != branch) {
			var op = body.opcode(row);
			if ((op == IrOpcode.FieldSet || op == IrOpcode.FieldGet) && body.resolve(body.operand(row, 0)) == object)
				uses++;
			else if (!scalarComputation(op)
				&& !(op == IrOpcode.Call && IrFreshArgumentClones.originalName(body.symbol(row).name) != null))
				return -1;
			row = body.nextRow(row);
		}
		if (uses == 0 || uses >= s.candUses[c] || !s.collectFields(s.candTypes[c]))
			return -1;
		IrPassScratch.filledInts(s.currentVal, s.fields.length, -1);
		row = body.nextRow(allocation);
		while (row != branch) {
			var op = body.opcode(row);
			if (op == IrOpcode.FieldSet || op == IrOpcode.FieldGet) {
				var field = s.fieldIndex(body.aux(row));
				if (field < 0 || s.fields[field].nativeLayout != null)
					return -1;
				switch s.fields[field].type {
					case I32, I64, F64, Bool:
					default: return -1;
				}
				if (op == IrOpcode.FieldGet) {
					if (s.currentVal[field] < 0
						|| body.valueTypeId(body.output(row)) != body.valueTypeId(IrValueId.of(s.currentVal[field])))
						return -1;
				} else
					s.currentVal[field] = body.resolve(body.operand(row, 1));
			}
			row = body.nextRow(row);
		}
		return uses;
	}

	static function afterPhis(s:IrBodyEscapeSroa, block:Int):Int {
		var body = s.requireBody(), row = body.firstRow(block);
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi)
			row = body.nextRow(row);
		return row;
	}

	/** Follow single-entry branches whose other edge skips publication and goes directly to the join. */
	static function guardedArm(s:IrBodyEscapeSroa, arm:Int, join:Int, guards:Int):Int {
		var body = s.requireBody();
		for (_ in 0...guards) {
			if (--s.sinkBudget < 0 || body.opcode(body.terminatorRow(s.graph.indexOf(arm))) != IrOpcode.Branch
				|| s.graph.successorCount(arm) != 2)
				return -1;
			var left = s.graph.successor(arm, 0), right = s.graph.successor(arm, 1);
			if (left != join && right != join)
				return -1;
			arm = left == join ? right : left;
			if (arm == join || s.graph.indexOf(arm) == 0 || s.graph.predecessorCount(arm) != 1)
				return -1;
		}
		return arm;
	}

	/** Count uses dominated by the proposed new definition. Phi operands belong to incoming edges. */
	static function publishingArmUses(s:IrBodyEscapeSroa, arm:Int, object:IrValueId, limit:Int):Int {
		var body = s.requireBody(), uses = 0, published = false;
		s.work.truncate(0);
		s.work.push(arm);
		while (s.work.length > 0 && uses < limit) {
			var id = s.work.pop();
			if (id == null)
				break;
			var row = afterPhis(s, s.graph.indexOf(id));
			while (row >= 0) {
				if (--s.sinkBudget < 0)
					return 0;
				for (i in 0...body.operandCount(row))
					if (body.resolve(body.operand(row, i)) == object) {
						uses++;
						switch body.opcode(row) {
							case IrOpcode.Call, IrOpcode.GlobalSet, IrOpcode.Return, IrOpcode.ArraySet:
								published = true;
							case IrOpcode.FieldSet if (i == 1):
								published = true;
							default:
						}
					}
				row = body.nextRow(row);
			}
			for (i in 0...s.domTree.childrenCount(id))
				s.work.push(s.domTree.childAt(id, i));
		}
		return published ? uses : 0;
	}

	static function scalarComputation(op:IrOpcode):Bool
		return switch op {
			case IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstBool, IrOpcode.ConstFloat, IrOpcode.Add,
				IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitOr, IrOpcode.BitXor, IrOpcode.ShiftLeft,
				IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less, IrOpcode.LessEqual,
				IrOpcode.Equal: true;
			default: false;
		};

	static function sinkObject(s:IrBodyEscapeSroa, home:Int, allocation:Int, target:Int, first:Int, bypass:Int,
			exit:Int):Void {
		var body = s.requireBody(), object = body.output(allocation);
		// Replay stores in order. A clone's arguments see the values at its call,
		// even if a later store changes the same field before the branch.
		var row = allocation;
		while (row >= 0) {
			var next = body.nextRow(row);
			if (body.opcode(row) == IrOpcode.FieldGet) {
				body.alias(body.output(row), IrValueId.of(s.currentVal[s.requiredField(body.aux(row))]));
				body.removeRow(home, row);
			} else if (row == allocation || body.opcode(row) == IrOpcode.FieldSet) {
				if (row != allocation)
					s.currentVal[s.requiredField(body.aux(row))] = body.resolve(body.operand(row, 1));
				body.removeRow(home, row);
				body.linkBefore(target, first, row);
			}
			row = next;
		}
		row = afterPhis(s, bypass);
		while (row >= 0 && body.opcode(row) == IrOpcode.FieldGet && body.resolve(body.operand(row, 0)) == object) {
			var next = body.nextRow(row), output = body.output(row), symbol = body.aux(row), where = body.position(row);
			var local = IrValueId.of(s.currentVal[s.requiredField(symbol)]);
			body.removeRow(bypass, row);
			if (exit >= 0) {
				var loaded = body.newValue(body.valueName(output), body.valueTypeId(output));
				body.beginRow();
				body.pushOperand(object);
				body.linkBefore(exit, body.terminatorRow(exit),
					body.endRow(IrOpcode.FieldGet, loaded, symbol, where));
				body.beginRow();
				var join = body.blockId(bypass), start = -1;
				for (i in 0...s.graph.predecessorCount(join)) {
					var from = s.graph.predecessor(join, i);
					body.pushOperand(from == body.blockId(exit) ? loaded : local);
					var at = body.pushInt(from);
					if (i == 0)
						start = at;
				}
				body.linkAfter(bypass, -1, body.endRow(IrOpcode.Phi, output, start, where));
			} else
				body.alias(output, local);
			row = next;
		}
	}

	/** Single-block fast path for `NewObject` SRoA: no CFG graph or phis needed. */
	static function replaceObjectSingleBlock(s:IrBodyEscapeSroa, candIdx:Int, object:IrValueId, home:Int,
			allocation:Int):Void {
		var body = s.requireBody(), fieldCount = s.fields.length;
		IrPassScratch.filledBools(s.fieldRead, fieldCount, false);
		var scan = body.nextRow(allocation);
		while (scan >= 0) {
			if (body.opcode(scan) == IrOpcode.FieldGet && s.isObjectAlias(candIdx, body.resolve(body.operand(scan, 0))))
				{
				var field = s.fieldIndex(body.aux(scan));
				if (field >= 0)
					s.fieldRead[field] = true;
			}
			scan = body.nextRow(scan);
		}
		IrPassScratch.filledInts(s.currentVal, fieldCount, -1);
		IrPassScratch.filledInts(s.zeros, fieldCount, -1);
		s.zeroBlock = home;
		s.zeroAnchor = body.previousRow(allocation);
		var objectName = body.valueName(object), provenance = body.position(allocation), falseVal = -1;
		var row = body.nextRow(allocation);
		body.removeRow(home, allocation);
		while (row >= 0) {
			var next = body.nextRow(row), opcode = body.opcode(row);
			if (opcode == IrOpcode.FieldSet && s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				var field = s.requiredField(body.aux(row));
				var value = body.resolve(body.operand(row, 1));
				if (s.fieldRead[field])
					value = s.normalizeStore(home, row, value, s.fields[field]);
				s.currentVal[field] = value;
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.FieldGet && s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				var field = s.requiredField(body.aux(row));
				var known = s.currentVal[field];
				body.alias(body.output(row),
					IrValueId.of(known >= 0 ? known : s.zeroFor(field, s.fields[field], objectName, provenance)));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.NullCheck
				&& body.operandCount(row) == 1 && s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
				&& (s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))
				|| s.isObjectAlias(candIdx, body.resolve(body.operand(row, 1))))) {
				if (falseVal < 0)
					falseVal = emitFalse(s, objectName, provenance);
				body.alias(body.output(row), IrValueId.of(falseVal));
				body.removeRow(home, row);
			} else if ((opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast) && body.operandCount(row) == 1
				&& s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
				body.removeRow(home, row);
			}
			row = next;
		}
	}

	/** Multi-block SSA construction for `NewObject` SRoA (dominance-frontier phis + dominator-tree renaming). */
	static function replaceObjectMultiBlock(s:IrBodyEscapeSroa, candIdx:Int, object:IrValueId, home:Int,
			allocation:Int):Bool {
		var body = s.requireBody(),
			graph = s.prepareGraph(),
			homeId = body.blockId(home),
			fieldCount = s.fields.length;
		IrPassScratch.filledBools(s.fieldRead, fieldCount, false);
		s.writerFields.truncate(0);
		s.writerBlocks.truncate(0);
		var reads:Map<String, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldSet || opcode == IrOpcode.FieldGet)
					&& s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					var field = s.requiredField(body.aux(row));
					if (opcode == IrOpcode.FieldSet) {
						var known = false;
						for (index in 0...s.writerFields.length)
							if (s.writerFields[index] == field && s.writerBlocks[index] == id) {
								known = true;
								break;
							}
						if (!known) {
							s.writerFields.push(field);
							s.writerBlocks.push(id);
						}
					} else {
						reads.set(s.fields[field].name, true);
						s.fieldRead[field] = true;
					}
				}
				row = body.nextRow(row);
			}
		}
		s.phiBlocks.truncate(0);
		s.phiFields.truncate(0);
		s.phiValues.truncate(0);
		s.phiInputs.truncate(0);
		for (name in reads.keys()) {
			var field = s.fieldByName(name);
			s.stamp++;
			var definedStamp = s.stamp;
			s.stamp++;
			var placedStamp = s.stamp;
			s.work.truncate(0);
			s.work.push(homeId);
			s.defined[homeId] = definedStamp;
			for (index in 0...s.writerFields.length) {
				var writer = s.writerBlocks[index];
				if (s.writerFields[index] == field && s.defined[writer] != definedStamp) {
					s.defined[writer] = definedStamp;
					s.work.push(writer);
				}
			}
			while (s.work.length > 0) {
				var current = s.work.pop();
				if (current == null)
					break;
				if (!graph.isReachable(current))
					continue;
				var entry = s.domTree.frontierFirst(current);
				while (entry >= 0) {
					var target = s.domTree.frontierTarget(entry);
					entry = s.domTree.frontierStep(entry);
					if (s.placed[target] == placedStamp || target == homeId || !s.dominates(homeId, target))
						continue;
					s.placed[target] = placedStamp;
					var phis = s.phisAt[target];
					if (phis == null) {
						phis = [];
						s.phisAt[target] = phis;
					}
					phis.set(name, s.phiBlocks.length);
					s.phiBlocks.push(target);
					s.phiFields.push(field);
					if (s.defined[target] != definedStamp) {
						s.defined[target] = definedStamp;
						s.work.push(target);
					}
				}
			}
		}
		var objectName = body.valueName(object), provenance = body.position(allocation), falseVal = -1;
		for (index in 0...s.phiBlocks.length) {
			var field = s.fields[s.phiFields[index]];
			s.phiValues.push(body.newValue(objectName + "." + field.name,
				body.typeId(IrTypeTools.valueType(field.type))));
		}
		IrPassScratch.filledInts(s.zeros, fieldCount, -1);
		IrPassScratch.filledInts(s.state, body.blockCount() * fieldCount, -1);
		s.zeroBlock = home;
		s.zeroAnchor = body.previousRow(allocation);
		s.work.truncate(0);
		s.workParents.truncate(0);
		s.work.push(homeId);
		s.workParents.push(-1);
		while (s.work.length > 0) {
			var id = s.work.pop(), parent = s.workParents.pop();
			if (id == null || parent == null)
				break;
			if (!graph.contains(id))
				throw new InternalError("Escape SRoA walked to an unknown block");
			var block = graph.indexOf(id), base = block * fieldCount;
			for (field in 0...fieldCount)
				s.state[base + field] = parent < 0 ? -1 : s.state[parent * fieldCount + field];
			var phis = s.phisAt[id];
			if (phis != null)
				for (_ => phi in phis)
					s.state[base + s.phiFields[phi]] = s.phiValues[phi];
			var row = body.firstRow(block);
			if (id == homeId) {
				row = body.nextRow(allocation);
				body.removeRow(block, allocation);
			}
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldSet || opcode == IrOpcode.FieldGet)
					&& s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					var field = s.requiredField(body.aux(row));
					if (opcode == IrOpcode.FieldSet) {
						var value = body.resolve(body.operand(row, 1));
						if (s.fieldRead[field])
							value = s.normalizeStore(block, row, value, s.fields[field]);
						s.state[base + field] = value;
					} else {
						var known = s.state[base + field];
						body.alias(body.output(row),
							IrValueId.of(known >= 0
							? known : s.zeroFor(field, s.fields[field], objectName, provenance)));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.NullCheck
					&& body.operandCount(row) == 1 && s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))
					|| s.isObjectAlias(candIdx, body.resolve(body.operand(row, 1))))) {
					if (falseVal < 0)
						falseVal = emitFalse(s, objectName, provenance);
					body.alias(body.output(row), IrValueId.of(falseVal));
					body.removeRow(block, row);
				} else if ((opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast) && body.operandCount(row) == 1
					&& s.isObjectAlias(candIdx, body.resolve(body.operand(row, 0)))) {
					body.removeRow(block, row);
				}
				row = next;
			}
			for (edge in 0...graph.successorCount(id)) {
				var successor = graph.successor(id, edge), successorPhis = s.phisAt[successor];
				if (successorPhis != null)
					for (_ => phi in successorPhis) {
						var field = s.phiFields[phi], known = s.state[base + field];
						s.phiInputs.push(phi);
						s.phiInputs.push(id);
						s.phiInputs.push(known >= 0
							? known : s.zeroFor(field, s.fields[field], objectName, provenance));
					}
			}
			var index = s.domTree.childrenCount(id);
			while (index > 0) {
				s.work.push(s.domTree.childAt(id, --index));
				s.workParents.push(block);
			}
		}
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), phis = s.phisAt[id];
			if (phis == null)
				continue;
			var after = -1;
			for (_ => phi in phis) {
				body.beginRow();
				var inputCount = Math.trunc(s.phiInputs.length / 3);
				for (input in 0...inputCount)
					if (s.phiInputs[input * 3] == phi)
						body.pushOperand(IrValueId.of(s.phiInputs[input * 3 + 2]));
				var start = 0, first = true;
				for (input in 0...inputCount)
					if (s.phiInputs[input * 3] == phi) {
						var at = body.pushInt(s.phiInputs[input * 3 + 1]);
						if (first)
							start = at;
						first = false;
					}
				var row = body.endRow(IrOpcode.Phi, IrValueId.of(s.phiValues[phi]), start, provenance);
				body.linkAfter(block, after, row);
				after = row;
			}
			s.phisAt[id] = null;
		}
		return true;
	}

	/** Single-block fast path for fixed-size `__array_alloc_*` SRoA (with optional fixed-count pushes). */
	static function replaceArraySingleBlock(s:IrBodyEscapeSroa, array:IrValueId, home:Int, allocation:Int,
			initLen:Int):Void {
		var body = s.requireBody();
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: throw new InternalError("Escape SRoA expected Array type for array candidate");
		};
		IrPassScratch.filledInts(s.currentVal, s.readIndices.length, -1);
		IrPassScratch.filledInts(s.zeros, s.readIndices.length, -1);
		s.zeroBlock = home;
		s.zeroAnchor = body.previousRow(allocation);
		var arrayName = body.valueName(array),
			provenance = body.position(allocation),
			curLen = initLen,
			sizeVal = -1,
			sizeValLen = -1,
			falseVal = -1;
		var row = body.nextRow(allocation);
		body.removeRow(home, allocation);
		while (row >= 0) {
			var next = body.nextRow(row), opcode = body.opcode(row);
			if (opcode == IrOpcode.ArraySet && body.resolve(body.operand(row, 0)) == array) {
				var slot = s.readIndices.indexOf(IrBodyEscapeSroa.constIntValue(body,
					body.resolve(body.operand(row, 1))));
				var value = body.resolve(body.operand(row, 2));
				if (slot >= 0)
					s.currentVal[slot] = s.normalizeStoreType(home, row, value, element, null);
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.ArrayGet && body.resolve(body.operand(row, 0)) == array) {
				var slot = s.readIndices.indexOf(IrBodyEscapeSroa.constIntValue(body,
					body.resolve(body.operand(row, 1))));
				var known = s.currentVal[slot];
				body.alias(body.output(row),
					IrValueId.of(known >= 0 ? known : zeroForElement(s, slot, element, arrayName, provenance)));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.ArraySize && body.resolve(body.operand(row, 0)) == array) {
				if (sizeVal < 0 || sizeValLen != curLen) {
					sizeVal = emitArrayLength(s, curLen, arrayName, provenance);
					sizeValLen = curLen;
				}
				body.alias(body.output(row), IrValueId.of(sizeVal));
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Call && s.isArrayPushSymbol(body.aux(row))
				&& body.operandCount(row) == 2 && body.resolve(body.operand(row, 0)) == array) {
				var slot = s.readIndices.indexOf(curLen);
				curLen++;
				var value = body.resolve(body.operand(row, 1));
				if (slot >= 0)
					s.currentVal[slot] = s.normalizeStoreType(home, row, value, element, null);
				var out = body.output(row);
				if (out.exists()) {
					if (sizeVal < 0 || sizeValLen != curLen) {
						sizeVal = emitArrayLength(s, curLen, arrayName, provenance);
						sizeValLen = curLen;
					}
					body.alias(out, IrValueId.of(sizeVal));
				}
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.NullCheck
				&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == array) {
				body.removeRow(home, row);
			} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
				&& (body.resolve(body.operand(row, 0)) == array || body.resolve(body.operand(row, 1)) == array)) {
				if (falseVal < 0)
					falseVal = emitFalse(s, arrayName, provenance);
				body.alias(body.output(row), IrValueId.of(falseVal));
				body.removeRow(home, row);
			}
			row = next;
		}
	}

	/** Multi-block SSA construction for fixed-size `__array_alloc_*` SRoA (with optional home-block pushes). */
	static function replaceArrayMultiBlock(s:IrBodyEscapeSroa, array:IrValueId, home:Int, allocation:Int, initLen:Int,
			finalLen:Int):Bool {
		var body = s.requireBody(),
			graph = s.prepareGraph(),
			homeId = body.blockId(home);
		var element = switch body.valueType(array) {
			case Array(e): e;
			default: return false;
		};
		var len = s.readIndices.length;
		s.writerFields.truncate(0);
		s.writerBlocks.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), id = body.blockId(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode == IrOpcode.ArraySet
					&& body.resolve(body.operand(row, 0)) == array) {
					var slot = s.readIndices.indexOf(IrBodyEscapeSroa.constIntValue(body,
						body.resolve(body.operand(row, 1))));
					if (slot >= 0) {
						var known = false;
						for (index in 0...s.writerFields.length)
							if (s.writerFields[index] == slot && s.writerBlocks[index] == id) {
								known = true;
								break;
							}
						if (!known) {
							s.writerFields.push(slot);
							s.writerBlocks.push(id);
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		s.phiBlocks.truncate(0);
		s.phiFields.truncate(0);
		s.phiValues.truncate(0);
		s.phiInputs.truncate(0);
		for (slot in 0...len) {
			var slotKey = '$slot';
			s.stamp++;
			var definedStamp = s.stamp;
			s.stamp++;
			var placedStamp = s.stamp;
			s.work.truncate(0);
			s.work.push(homeId);
			s.defined[homeId] = definedStamp;
			for (index in 0...s.writerFields.length) {
				var writer = s.writerBlocks[index];
				if (s.writerFields[index] == slot && s.defined[writer] != definedStamp) {
					s.defined[writer] = definedStamp;
					s.work.push(writer);
				}
			}
			while (s.work.length > 0) {
				var current = s.work.pop();
				if (current == null)
					break;
				if (!graph.isReachable(current))
					continue;
				var entry = s.domTree.frontierFirst(current);
				while (entry >= 0) {
					var target = s.domTree.frontierTarget(entry);
					entry = s.domTree.frontierStep(entry);
					if (s.placed[target] == placedStamp || target == homeId || !s.dominates(homeId, target))
						continue;
					s.placed[target] = placedStamp;
					var phis = s.phisAt[target];
					if (phis == null) {
						phis = [];
						s.phisAt[target] = phis;
					}
					phis.set(slotKey, s.phiBlocks.length);
					s.phiBlocks.push(target);
					s.phiFields.push(slot);
					if (s.defined[target] != definedStamp) {
						s.defined[target] = definedStamp;
						s.work.push(target);
					}
				}
			}
		}
		var arrayName = body.valueName(array),
			provenance = body.position(allocation),
			heldTypeId = body.typeId(IrTypeTools.valueType(element)),
			sizeVal = -1,
			sizeValLen = -1,
			falseVal = -1;
		for (index in 0...s.phiBlocks.length)
			s.phiValues.push(body.newValue(arrayName + "." + s.phiFields[index], heldTypeId));
		IrPassScratch.filledInts(s.zeros, len, -1);
		IrPassScratch.filledInts(s.state, body.blockCount() * len, -1);
		s.zeroBlock = home;
		s.zeroAnchor = body.previousRow(allocation);
		s.work.truncate(0);
		s.workParents.truncate(0);
		s.work.push(homeId);
		s.workParents.push(-1);
		while (s.work.length > 0) {
			var id = s.work.pop(), parent = s.workParents.pop();
			if (id == null || parent == null)
				break;
			if (!graph.contains(id))
				throw new InternalError("Escape SRoA walked to an unknown block");
			var block = graph.indexOf(id), base = block * len;
			for (slot in 0...len)
				s.state[base + slot] = parent < 0 ? -1 : s.state[parent * len + slot];
			var phis = s.phisAt[id];
			if (phis != null)
				for (_ => phi in phis)
					s.state[base + s.phiFields[phi]] = s.phiValues[phi];
			var row = body.firstRow(block), curLen = finalLen;
			if (id == homeId) {
				curLen = initLen;
				row = body.nextRow(allocation);
				body.removeRow(block, allocation);
			}
			while (row >= 0) {
				var next = body.nextRow(row), opcode = body.opcode(row);
				if ((opcode == IrOpcode.ArraySet || opcode == IrOpcode.ArrayGet)
					&& body.resolve(body.operand(row, 0)) == array) {
					var slot = s.readIndices.indexOf(IrBodyEscapeSroa.constIntValue(body,
						body.resolve(body.operand(row, 1))));
					if (opcode == IrOpcode.ArraySet) {
						var value = body.resolve(body.operand(row, 2));
						if (slot >= 0)
							s.state[base + slot] = s.normalizeStoreType(block, row, value, element, null);
					} else {
						var known = s.state[base + slot];
						body.alias(body.output(row),
							IrValueId.of(known >= 0 ? known : zeroForElement(s, slot, element, arrayName, provenance)));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.ArraySize && body.resolve(body.operand(row, 0)) == array) {
					if (sizeVal < 0 || sizeValLen != curLen) {
						sizeVal = emitArrayLength(s, curLen, arrayName, provenance);
						sizeValLen = curLen;
					}
					body.alias(body.output(row), IrValueId.of(sizeVal));
					body.removeRow(block, row);
				} else if (id == homeId && opcode == IrOpcode.Call && s.isArrayPushSymbol(body.aux(row))
					&& body.operandCount(row) == 2 && body.resolve(body.operand(row, 0)) == array) {
					var slot = s.readIndices.indexOf(curLen);
					curLen++;
					var value = body.resolve(body.operand(row, 1));
					if (slot >= 0)
						s.state[base + slot] = s.normalizeStoreType(block, row, value, element, null);
					var out = body.output(row);
					if (out.exists()) {
						if (sizeVal < 0 || sizeValLen != curLen) {
							sizeVal = emitArrayLength(s, curLen, arrayName, provenance);
							sizeValLen = curLen;
						}
						body.alias(out, IrValueId.of(sizeVal));
					}
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.NullCheck
					&& body.operandCount(row) == 1 && body.resolve(body.operand(row, 0)) == array) {
					body.removeRow(block, row);
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (body.resolve(body.operand(row, 0)) == array || body.resolve(body.operand(row, 1)) == array)) {
					if (falseVal < 0)
						falseVal = emitFalse(s, arrayName, provenance);
					body.alias(body.output(row), IrValueId.of(falseVal));
					body.removeRow(block, row);
				}
				row = next;
			}
			for (edge in 0...graph.successorCount(id)) {
				var successor = graph.successor(id, edge), successorPhis = s.phisAt[successor];
				if (successorPhis != null)
					for (_ => phi in successorPhis) {
						var slot = s.phiFields[phi], known = s.state[base + slot];
						s.phiInputs.push(phi);
						s.phiInputs.push(id);
						s.phiInputs.push(known >= 0 ? known : zeroForElement(s, slot, element, arrayName, provenance));
					}
			}
			var index = s.domTree.childrenCount(id);
			while (index > 0) {
				s.work.push(s.domTree.childAt(id, --index));
				s.workParents.push(block);
			}
		}
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), phis = s.phisAt[id];
			if (phis == null)
				continue;
			var after = -1;
			for (_ => phi in phis) {
				body.beginRow();
				var inputCount = Math.trunc(s.phiInputs.length / 3);
				for (input in 0...inputCount)
					if (s.phiInputs[input * 3] == phi)
						body.pushOperand(IrValueId.of(s.phiInputs[input * 3 + 2]));
				var start = 0, first = true;
				for (input in 0...inputCount)
					if (s.phiInputs[input * 3] == phi) {
						var at = body.pushInt(s.phiInputs[input * 3 + 1]);
						if (first)
							start = at;
						first = false;
					}
				var row = body.endRow(IrOpcode.Phi, IrValueId.of(s.phiValues[phi]), start, provenance);
				body.linkAfter(block, after, row);
				after = row;
			}
			s.phisAt[id] = null;
		}
		return true;
	}

	static function emitArrayLength(s:IrBodyEscapeSroa, len:Int, arrayName:String, provenance:IrPosition):Int {
		var body = s.requireBody();
		var value = body.newValue(arrayName + ".length", body.typeId(I32));
		body.beginRow();
		var row = body.endRow(IrOpcode.ConstInt, value, len, provenance);
		body.linkAfter(s.zeroBlock, s.zeroAnchor, row);
		s.zeroAnchor = row;
		return value;
	}

	static function emitFalse(s:IrBodyEscapeSroa, name:String, provenance:IrPosition):Int {
		var body = s.requireBody();
		var value = body.newValue(name + ".isNull", body.typeId(Bool));
		body.beginRow();
		var row = body.endRow(IrOpcode.ConstBool, value, 0, provenance);
		body.linkAfter(s.zeroBlock, s.zeroAnchor, row);
		s.zeroAnchor = row;
		return value;
	}

	static function zeroForElement(s:IrBodyEscapeSroa, slot:Int, declared:IrType, arrayName:String,
			provenance:IrPosition):Int {
		var body = s.requireBody();
		var known = s.zeros[slot];
		if (known >= 0)
			return known;
		var held = IrTypeTools.valueType(declared),
			value = body.newValue(arrayName + "." + slot, body.typeId(held));
		s.zeros[slot] = value;
		var row = IrStoreNormalization.zeroRow(body, value, held, provenance);
		body.linkAfter(s.zeroBlock, s.zeroAnchor, row);
		s.zeroAnchor = row;
		return value;
	}

	/** Replaces a non-escaping `MakeEnum` and all its `EnumIndex`/`EnumField`/`Equal(..., ConstNull)` uses across any CFG. */
	static function replaceEnum(s:IrBodyEscapeSroa, enumVal:IrValueId, home:Int, allocation:Int):Void {
		var body = s.requireBody(),
			tag = body.auxInt(allocation, 1),
			provenance = body.position(allocation);
		s.enumUseBlocks.truncate(0);
		s.enumUseRows.truncate(0);
		var needsTag = false, needsFalse = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.EnumIndex || opcode == IrOpcode.EnumField)
					&& body.resolve(body.operand(row, 0)) == enumVal) {
					s.enumUseBlocks.push(block);
					s.enumUseRows.push(row);
					if (opcode == IrOpcode.EnumIndex)
						needsTag = true;
				} else if (opcode == IrOpcode.Equal && body.operandCount(row) == 2
					&& (body.resolve(body.operand(row, 0)) == enumVal
					|| body.resolve(body.operand(row, 1)) == enumVal)) {
					s.enumUseBlocks.push(block);
					s.enumUseRows.push(row);
					needsFalse = true;
				}
				row = body.nextRow(row);
			}
		}
		var tagValue = IrValueId.of(-1), falseValue = IrValueId.of(-1);
		if (needsTag) {
			tagValue = body.newValue(body.valueName(enumVal) + ".tag", body.typeId(I32));
			body.beginRow();
			var tagRow = body.endRow(IrOpcode.ConstInt, tagValue, tag, provenance);
			body.linkBefore(home, allocation, tagRow);
		}
		if (needsFalse) {
			falseValue = body.newValue(body.valueName(enumVal) + ".isNull", body.typeId(Bool));
			body.beginRow();
			var falseRow = body.endRow(IrOpcode.ConstBool, falseValue, 0, provenance);
			body.linkBefore(home, allocation, falseRow);
		}
		for (index in 0...s.enumUseRows.length) {
			var block = s.enumUseBlocks[index], row = s.enumUseRows[index];
			var opcode = body.opcode(row);
			if (opcode == IrOpcode.EnumIndex) {
				body.alias(body.output(row), tagValue);
			} else if (opcode == IrOpcode.EnumField) {
				var fieldIdx = body.auxInt(row, 1);
				body.alias(body.output(row), body.resolve(body.operand(allocation, fieldIdx)));
			} else {
				body.alias(body.output(row), falseValue);
			}
			body.removeRow(block, row);
		}
		body.removeRow(home, allocation);
	}
}
