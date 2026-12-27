package compiler.ir.passes.cleanup;

import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;

/** Thread linear edges through empty jump blocks while preserving SSA phi edges. */
class IrJumpThreading {
	// The passes run on a body, in place (docs/design/IR_CORE_COLUMNS.md); each says whether it changed the body.

	/** Whether the block (an index) holds a try region's instruction: its rows have semantics normal edges do not show. */
	static function hasTryRows(body:IrBody, block:Int):Bool {
		var row = body.firstRow(block);
		while (row >= 0) {
			switch body.opcode(row) {
				case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch: return true;
				default:
			}
			row = body.nextRow(row);
		}
		return false;
	}

	/** Whether the block (an index) is only a terminator. */
	static inline function onlyTerminator(body:IrBody, block:Int):Bool {
		var terminator = body.terminatorRow(block);
		return terminator >= 0 && body.firstRow(block) == terminator;
	}

	static function blockLimit(body:IrBody):Int {
		var size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		return size;
	}

	/**
	 * Read-only check for whether `runBody(body, scratch)` would thread at least one edge.
	 * Avoids thawing or copying a frozen body when no empty-jump block is threadable.
	 */
	public static function hasCandidate(body:IrBody, scratch:IrPassScratch):Bool {
		var count = body.blockCount();
		if (count < 3)
			return false;
		var candidate = false;
		for (block in 1...count)
			if (onlyTerminator(body, block) && body.opcode(body.terminatorRow(block)) == IrOpcode.Jump) {
				candidate = true;
				break;
			}
		if (!candidate)
			return false;
		var graph = scratch.bodyGraph.reset(body), size = blockLimit(body), external = scratch.marked;
		external.clear();
		var hasAnyTry = body.mayContain(IrOpcode.BeginTry) || body.mayContain(IrOpcode.EndTry)
			|| body.mayContain(IrOpcode.Catch);
		for (block in 0...count) {
			var id = body.blockId(block), reachable = graph.isReachable(id);
			if (!reachable) {
				var terminator = body.terminatorRow(block);
				if (terminator >= 0)
					for (index in 0...body.successorCount(terminator))
						external.add(body.successor(terminator, index));
			}
			if (!reachable || hasAnyTry) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.Phi if (!reachable):
							for (index in 0...body.operandCount(row))
								external.add(body.auxInt(row, index));
						case IrOpcode.BeginTry:
							external.add(body.auxInt(row, 0));
							external.add(body.auxInt(row, 1));
						case IrOpcode.EndTry:
							external.add(body.auxInt(row, 0));
						case IrOpcode.Catch:
							external.add(id);
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
		var entry = body.blockId(0);
		var jumpTarget = IrPassScratch.filledInts(scratch.firstInts, size, -1), anyEmpty = false;
		for (block in 0...count) {
			var id = body.blockId(block);
			if (id == entry || !onlyTerminator(body, block) || !graph.isReachable(id) || external.has(id))
				continue;
			var terminator = body.terminatorRow(block);
			var target = body.opcode(terminator) == IrOpcode.Jump ? body.aux(terminator) : -1;
			if (target < 0 || target == id || !graph.contains(target))
				continue;
			jumpTarget[id] = target;
			anyEmpty = true;
		}
		if (!anyEmpty)
			return false;
		var finalTargets = IrPassScratch.filledInts(scratch.secondInts, size, -2),
			lastHops = IrPassScratch.filledInts(scratch.thirdInts, size, -1),
			chain = scratch.blockList;
		for (id in 0...size) {
			if (jumpTarget[id] < 0 || finalTargets[id] != -2)
				continue;
			chain.truncate(0);
			var cur = id;
			while (cur >= 0 && cur < size && jumpTarget[cur] >= 0 && finalTargets[cur] == -2) {
				finalTargets[cur] = -3;
				chain.push(cur);
				cur = jumpTarget[cur];
			}
			var dest:Int, hop:Int;
			if (cur >= 0 && cur < size && jumpTarget[cur] >= 0) {
				if (finalTargets[cur] == -3 || finalTargets[cur] == -1) {
					dest = -1;
					hop = -1;
				} else {
					dest = finalTargets[cur];
					hop = lastHops[cur];
				}
			} else {
				dest = cur;
				hop = chain[chain.length - 1];
			}
			for (index in 0...chain.length) {
				var node = chain[index];
				finalTargets[node] = dest;
				lastHops[node] = hop;
			}
		}
		for (pred in graph.order) {
			if (pred < size && jumpTarget[pred] >= 0)
				continue;
			var predBlock = graph.indexOf(pred);
			if (hasAnyTry && hasTryRows(body, predBlock))
				continue;
			var terminator = body.terminatorRow(predBlock);
			if (terminator < 0)
				continue;
			var targets = targetCount(body, terminator);
			if (targets == 0)
				continue;
			for (index in 0...targets) {
				var mid = targetAt(body, terminator, index);
				if (mid < 0 || mid >= size || jumpTarget[mid] < 0)
					continue;
				var dest = finalTargets[mid];
				if (dest < 0)
					continue;
				var hop = lastHops[mid];
				var destBlock = graph.indexOf(dest);
				if (!blockHasPhis(body, destBlock))
					return true;
				var mode = phiThreadMode(body, destBlock, pred, hop);
				if ((mode == 1 && targets == 1) || mode == 2 || mid != hop)
					return true;
			}
		}
		return false;
	}

	/**
	 * Threads edges through blocks that only jump, in a function of three blocks or more. Try-bearing blocks and `BeginTry`/
	 * `EndTry` targets are kept intact so handler and cleanup semantics are preserved. Edges into phi-bearing blocks are threaded
	 * whenever the predecessor does not already reach the target with a conflicting phi value; otherwise a multi-hop chain still
	 * shortens to its final hop before the phi block.
	 */
	public static function runBody(body:IrBody, scratch:IrPassScratch):Bool {
		var count = body.blockCount();
		if (count < 3)
			return false;
		var candidate = false;
		for (block in 1...count)
			if (onlyTerminator(body, block) && body.opcode(body.terminatorRow(block)) == IrOpcode.Jump) {
				candidate = true;
				break;
			}
		if (!candidate)
			return false;
		var graph = scratch.bodyGraph.reset(body), size = blockLimit(body), external = scratch.marked;
		external.clear();
		var hasAnyTry = body.mayContain(IrOpcode.BeginTry) || body.mayContain(IrOpcode.EndTry)
			|| body.mayContain(IrOpcode.Catch);
		for (block in 0...count) {
			var id = body.blockId(block), reachable = graph.isReachable(id);
			if (!reachable) {
				var terminator = body.terminatorRow(block);
				if (terminator >= 0)
					for (index in 0...body.successorCount(terminator))
						external.add(body.successor(terminator, index));
			}
			if (!reachable || hasAnyTry) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.Phi if (!reachable):
							for (index in 0...body.operandCount(row))
								external.add(body.auxInt(row, index));
						case IrOpcode.BeginTry:
							external.add(body.auxInt(row, 0));
							external.add(body.auxInt(row, 1));
						case IrOpcode.EndTry:
							external.add(body.auxInt(row, 0));
						case IrOpcode.Catch:
							external.add(id);
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
		var entry = body.blockId(0);
		// By block id: the target of an eligible empty-jump block, or -1 when the block is not one.
		var jumpTarget = IrPassScratch.filledInts(scratch.firstInts, size, -1), anyEmpty = false;
		for (block in 0...count) {
			var id = body.blockId(block);
			if (id == entry || !onlyTerminator(body, block) || !graph.isReachable(id) || external.has(id))
				continue;
			var terminator = body.terminatorRow(block);
			var target = body.opcode(terminator) == IrOpcode.Jump ? body.aux(terminator) : -1;
			if (target < 0 || target == id || !graph.contains(target))
				continue;
			jumpTarget[id] = target;
			anyEmpty = true;
		}
		if (!anyEmpty)
			return false;
		// Resolve chains of eligible empty-jump blocks in O(V):
		// finalTargets[id]: -2 = unvisited, -3 = visiting, -1 = cycle, >= 0 = first non-empty-jump target.
		// lastHops[id]: the last empty-jump block in the chain before finalTargets[id].
		var finalTargets = IrPassScratch.filledInts(scratch.secondInts, size, -2),
			lastHops = IrPassScratch.filledInts(scratch.thirdInts, size, -1),
			chain = scratch.blockList;
		for (id in 0...size) {
			if (jumpTarget[id] < 0 || finalTargets[id] != -2)
				continue;
			chain.truncate(0);
			var cur = id;
			while (cur >= 0 && cur < size && jumpTarget[cur] >= 0 && finalTargets[cur] == -2) {
				finalTargets[cur] = -3;
				chain.push(cur);
				cur = jumpTarget[cur];
			}
			var dest:Int, hop:Int;
			if (cur >= 0 && cur < size && jumpTarget[cur] >= 0) {
				if (finalTargets[cur] == -3 || finalTargets[cur] == -1) {
					dest = -1;
					hop = -1;
				} else {
					dest = finalTargets[cur];
					hop = lastHops[cur];
				}
			} else {
				dest = cur;
				hop = chain[chain.length - 1];
			}
			for (index in 0...chain.length) {
				var node = chain[index];
				finalTargets[node] = dest;
				lastHops[node] = hop;
			}
		}
		var changed = false;
		for (pred in graph.order) {
			if (pred < size && jumpTarget[pred] >= 0)
				continue;
			var predBlock = graph.indexOf(pred);
			if (hasAnyTry && hasTryRows(body, predBlock))
				continue;
			var terminator = body.terminatorRow(predBlock);
			if (terminator < 0)
				continue;
			var targets = targetCount(body, terminator);
			if (targets == 0)
				continue;
			for (index in 0...targets) {
				var mid = targetAt(body, terminator, index);
				if (mid < 0 || mid >= size || jumpTarget[mid] < 0)
					continue;
				var dest = finalTargets[mid];
				if (dest < 0)
					continue;
				var hop = lastHops[mid];
				var destBlock = graph.indexOf(dest);
				if (!blockHasPhis(body, destBlock)) {
					setTargetAt(body, terminator, index, dest);
					changed = true;
				} else {
					var mode = phiThreadMode(body, destBlock, pred, hop);
					// Threading a multi-successor terminator (`Branch`/`Switch`) directly into a phi-bearing block creates a
					// critical edge that backends must re-split with extra jumps and moves; only thread single-successor `Jump`
					// edges (or already-matching edges, `mode == 2`), while still shortening multi-hop chains to `hop`.
					if (mode == 1 && targets == 1) {
						// A direct hop with no other predecessor dies on this redirect. Reuse its input.
						var replace = mid == hop && graph.predecessorCount(hop) == 1;
						threadPhiInputs(body, destBlock, pred, hop, replace);
						setTargetAt(body, terminator, index, dest);
						changed = true;
					} else if (mode == 2) {
						setTargetAt(body, terminator, index, dest);
						changed = true;
					} else if (mid != hop) {
						// Cannot thread into `dest` (conflicting phi input or critical edge), but still bypass intermediate hops.
						setTargetAt(body, terminator, index, hop);
						changed = true;
					}
				}
			}
		}
		if (!changed)
			return false;
		graph.reset(body);
		var block = count - 1;
		while (block >= 0) {
			var id = body.blockId(block);
			if (id < size && jumpTarget[id] >= 0 && !graph.isReachable(id)) {
				body.removeBlock(block);
				block--;
				continue;
			}
			if (graph.isReachable(id)) {
				var row = body.firstRow(block);
				while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
					var input = body.operandCount(row) - 1;
					while (input >= 0) {
						var from = body.auxInt(row, input);
						if (from >= 0 && from < size && jumpTarget[from] >= 0 && !graph.isReachable(from))
							body.removePhiInput(row, input);
						input--;
					}
					row = body.nextRow(row);
				}
			}
			block--;
		}
		return true;
	}

	/** The value phi `row` takes from predecessor `from`, or an invalid `IrValueId` when `from` is absent. */
	static function phiInputValue(body:IrBody, row:Int, from:Int):IrValueId {
		for (index in 0...body.operandCount(row))
			if (body.auxInt(row, index) == from)
				return body.operand(row, index);
		return IrValueId.of(-1);
	}

	/**
	 * Whether `pred` can thread into phi-bearing `targetBlock` carrying `hop`'s phi values:
	 * 1 = `pred` is not yet a predecessor of `targetBlock` (add new phi inputs),
	 * 2 = `pred` already reaches `targetBlock` and every phi agrees with `hop` (reuse existing inputs),
	 * 0 = conflict (cannot thread into `targetBlock`).
	 */
	static function phiThreadMode(body:IrBody, targetBlock:Int, pred:Int, hop:Int):Int {
		var row = body.firstRow(targetBlock), alreadyPresent = false, checkedFirst = false;
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			var incoming = phiInputValue(body, row, hop);
			if (!incoming.exists())
				return 0;
			var existing = phiInputValue(body, row, pred);
			if (!checkedFirst) {
				alreadyPresent = existing.exists();
				checkedFirst = true;
				if (!alreadyPresent)
					return 1;
			}
			if (existing != incoming)
				return 0;
			row = body.nextRow(row);
		}
		return alreadyPresent ? 2 : 1;
	}

	static function threadPhiInputs(body:IrBody, targetBlock:Int, pred:Int, hop:Int, replace:Bool):Void {
		var row = body.firstRow(targetBlock);
		while (row >= 0 && body.opcode(row) == IrOpcode.Phi) {
			for (index in 0...body.operandCount(row))
				if (body.auxInt(row, index) == hop) {
					if (replace)
						body.redirectPhiInput(row, index, pred);
					else
						body.addPhiInput(row, pred, body.operand(row, index));
					break;
				}
			row = body.nextRow(row);
		}
	}

	/** How many target fields a terminator row has: a jump's, a branch's two, a switch's otherwise and targets. */
	static function targetCount(body:IrBody, row:Int):Int
		return switch body.opcode(row) {
			case IrOpcode.Jump: 1;
			case IrOpcode.Branch: 2;
			case IrOpcode.Switch: 1 + body.auxInt(row, 1);
			default: 0;
		};

	/** Target field `index` of a terminator row (a switch's otherwise first, then its targets). */
	static function targetAt(body:IrBody, row:Int, index:Int):Int
		return switch body.opcode(row) {
			case IrOpcode.Jump: body.aux(row);
			case IrOpcode.Switch: body.auxInt(row, index == 0 ? 0 : index + 1);
			default: body.auxInt(row, index);
		};

	static function setTargetAt(body:IrBody, row:Int, index:Int, target:Int):Void
		switch body.opcode(row) {
			case IrOpcode.Jump: body.setAux(row, target);
			case IrOpcode.Switch: body.setAuxInt(row, index == 0 ? 0 : index + 1, target);
			default: body.setAuxInt(row, index, target);
		}

	static function blockHasPhis(body:IrBody, block:Int):Bool {
		var row = body.firstRow(block);
		while (row >= 0) {
			if (body.opcode(row) == IrOpcode.Phi)
				return true;
			row = body.nextRow(row);
		}
		return false;
	}

	/** Whether block `block` (an index, or -1) already transfers to `target`. */
	static function bodyReaches(body:IrBody, block:Int, target:Int):Bool {
		var terminator = block >= 0 ? body.terminatorRow(block) : -1;
		if (terminator < 0)
			return false;
		for (index in 0...body.successorCount(terminator))
			if (body.successor(terminator, index) == target)
				return true;
		return false;
	}

	/**
	 * `a || b` and `a && b` become a Bool through a phi, and an `if` then branches on it: a block whose only instruction is a phi of
	 * Bools, used only by the block's own branch. A predecessor that feeds it a constant jumps straight to the side that constant
	 * selects, so the Bool is never made on that path; a block every predecessor skips is dropped. Only targets without phis are
	 * threaded to, so no phi gains an input.
	 */
	public static function threadConstantBranchesBody(body:IrBody, scratch:IrPassScratch):Bool {
		var count = body.blockCount();
		if (count < 2 || !body.mayContain(IrOpcode.Phi) || !body.mayContain(IrOpcode.Branch))
			return false;
		inline function phiBranch(block:Int):Bool {
			var first = body.firstRow(block), terminator = body.terminatorRow(block);
			return terminator >= 0 && first != terminator && body.nextRow(first) == terminator
				&& body.opcode(first) == IrOpcode.Phi && body.opcode(terminator) == IrOpcode.Branch
				&& body.operand(terminator, 0) == body.output(first);
		}
		var shaped = false;
		for (block in 1...count)
			if (phiBranch(block)) {
				shaped = true;
				break;
			}
		if (!shaped)
			return false;
		// By value id: the constant a ConstBool gives (0 or 1, else -1), and how many operands read it.
		var constants = IrPassScratch.filledInts(scratch.firstInts, body.valueLimit(), -1),
			uses = IrPassScratch.filledInts(scratch.secondInts, body.valueLimit(), 0);
		for (block in 0...count) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ConstBool:
						constants[body.output(row)] = body.aux(row);
					case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
						return false;
					default:
				}
				for (index in 0...body.operandCount(row))
					uses[body.operand(row, index)]++;
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			uses[body.bindingValue(index)]++;
		var size = blockLimit(body), indices = IrPassScratch.filledInts(scratch.thirdInts, size, -1);
		for (block in 0...count)
			indices[body.blockId(block)] = block;
		inline function indexOf(id:Int):Int
			return id >= 0 && id < size ? indices[id] : -1;
		// Threads, as (from, through, to): `from` now goes to `to` where it went to `through`. Inputs, as (phi, from, value): a
		// phi of `to` gains `value` from `from`.
		var threads = scratch.firstTuples, inputs = scratch.secondTuples;
		threads.truncate(0);
		inputs.truncate(0);
		function threaded(from:Int, to:Int):Bool {
			var index = 0;
			while (index < threads.length) {
				if (threads[index] == from && threads[index + 2] == to)
					return true;
				index += 3;
			}
			return false;
		}
		for (block in 1...count) {
			if (!phiBranch(block))
				continue;
			var id = body.blockId(block), first = body.firstRow(block), terminator = body.terminatorRow(block);
			var phi = body.output(first), yes = body.auxInt(terminator, 0), no = body.auxInt(terminator, 1);
			if (uses[phi] != 1 || yes == id || no == id || indexOf(yes) < 0 || indexOf(no) < 0)
				continue;
			for (input in 0...body.operandCount(first)) {
				var from = body.auxInt(first, input), value = body.operand(first, input);
				var target = constants[value] >= 0 ? (constants[value] == 1 ? yes : no) : -1,
					targetBlock = indexOf(target);
				// A target with phis gets an input for the new edge, so a predecessor that already reaches it (it would then have
				// two edges in) is not threaded there.
				if (targetBlock < 0 || from == id || from == target
					|| (blockHasPhis(body, targetBlock) && (bodyReaches(body, indexOf(from), target)
					|| threaded(from, target))))
					continue;
				threads.push(from);
				threads.push(id);
				threads.push(target);
				// What each of the target's phis took from this block, it now takes from the predecessor: the predecessor's
				// constant for the block's own phi, or a value from a block that dominates this one, and so the predecessor.
				var row = body.firstRow(targetBlock);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Phi)
						for (targetInput in 0...body.operandCount(row))
							if (body.auxInt(row, targetInput) == id) {
								var targetValue = body.operand(row, targetInput);
								inputs.push(body.output(row));
								inputs.push(from);
								inputs.push(targetValue == phi ? value : targetValue);
							}
					row = body.nextRow(row);
				}
			}
		}
		if (threads.length == 0)
			return false;
		function skips(through:Int, from:Int):Bool {
			var index = 0;
			while (index < threads.length) {
				if (threads[index + 1] == through && threads[index] == from)
					return true;
				index += 3;
			}
			return false;
		}
		function skipped(through:Int):Bool {
			var index = 1;
			while (index < threads.length) {
				if (threads[index] == through)
					return true;
				index += 3;
			}
			return false;
		}
		// The last thread recorded for an edge is the one it takes.
		function redirect(from:Int, to:Int):Int {
			var index = threads.length - 3;
			while (index >= 0) {
				if (threads[index] == from && threads[index + 1] == to)
					return threads[index + 2];
				index -= 3;
			}
			return to;
		}
		var block = count - 1;
		while (block >= 0) {
			var id = body.blockId(block);
			if (!skipped(id)) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Phi) {
						var output:Int = body.output(row), index = 0;
						while (index < inputs.length) {
							if (inputs[index] == output)
								body.addPhiInput(row, inputs[index + 1], IrValueId.of(inputs[index + 2]));
							index += 3;
						}
					}
					row = body.nextRow(row);
				}
			} else {
				var first = body.firstRow(block), input = body.operandCount(first) - 1;
				while (input >= 0) {
					if (skips(id, body.auxInt(first, input)))
						body.removePhiInput(first, input);
					input--;
				}
				// Every predecessor jumps past it: nothing reaches the block.
				if (body.operandCount(first) == 0) {
					body.removeBlock(block);
					block--;
					continue;
				}
			}
			var terminator = body.terminatorRow(block);
			if (terminator >= 0)
				for (index in 0...targetCount(body, terminator)) {
					var target = targetAt(body, terminator, index), redirected = redirect(id, target);
					if (redirected != target)
						setTargetAt(body, terminator, index, redirected);
				}
			block--;
		}
		IrUnreachableBlocks.removeBody(body, scratch);
		return true;
	}
}
