package compiler.backend.hl.lower;

import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;
import compiler.ir.analysis.IrScratchArena;
import std.memory.Arena;
import std.memory.Arena.ArenaSlice;

/**
 * Register allocation for a lowered HashLink function. The lowering gives every value a register of its own; here values of the same
 * type whose live ranges do not overlap share one, so a function has about as many registers as values it holds at once.
 *
 * HashLink writes each register's type in the module and a register number above 127 in two bytes, and the JIT gives each register a
 * stack slot: fewer registers make the module smaller and its frames smaller. Release builds only: a debugger shows a variable as
 * the register its assignment wrote, which a later value may then reuse.
 *
 * Exact live intervals are computed in instruction order via a backward per-block walk over block-level liveness, using
 * half-open sub-instruction positions (`2 * i` for reads, `2 * i + 1` for writes) so a register whose last use is at
 * instruction `i` can share its slot with a register defined at `i`, and registers with lifetime holes can share slots
 * across non-overlapping intervals. A trap's handler can be entered from any instruction while the trap is active, so
 * every register live into a handler stays live throughout each block it protects. Arguments keep their registers, and
 * a register whose address is taken (`Ref`) keeps a slot of its own.
 */
class HlRegisterAllocation {
	// Scratch kept from one function to the next: lowering a program allocates each array once, at the size of its largest function.
	final pinned:Array<Bool> = [];
	/** The instruction of each label id, or -1. */
	final labels:Array<Int> = [];
	final starts:Array<Bool> = [];
	final blockStarts:Array<Int> = [];
	final blockOf:Array<Int> = [];

	/** The successors of block `b` are `successors[successorStart[b] ... successorStart[b + 1] - 1]`. */
	final successorStart:Array<Int> = [];

	final successors:Array<Int> = [];
	final thrown:Array<Int> = [];
	final regHead:Array<Int> = [];
	final rangeStart:Array<Int> = [];
	final rangeEnd:Array<Int> = [];
	final rangeNext:Array<Int> = [];
	final mapping:Array<Int> = [];
	final order:Array<Int> = [];

	/** Per sub-instruction position (`2 * length`), how many registers start there, then where the first goes in `order`. */
	final firstCounts:Array<Int> = [];

	final slotEnd:Array<Int> = [];
	final slotCursor:Array<Int> = [];
	final slotIntervals:Array<Array<Int>> = [];
	final mergedScratch:Array<Int> = [];
	final slotsByType:Map<Int, Array<Int>> = [];

	/** The types whose slots the last function used, emptied for the next; and the types of its slots. */
	final typesWithSlots:Array<Int> = [];

	final types:Array<Int> = [];

	/** Scratch for per-instruction operand collection during the backward interval walk. */
	final readRegs:Array<Int> = [];

	var writtenReg = -1;

	/**
	 * Per register, for `foldIncrements`: how often the function writes it, whether that one write loads 1, and the block it was
	 * last loaded with 1 in (-1 once written otherwise).
	 */
	final writeCounts:Array<Int> = [];

	final writtenOnceWithOne:Array<Bool> = [];
	final oneInBlock:Array<Int> = [];

	/** Copy-coalescing adjacency list per register for `run`: all `Move` partners of a register. */
	final moveHead:Array<Int> = [];

	final moveTarget:Array<Int> = [];
	final moveNext:Array<Int> = [];

	/** Scratch for `cleanup`: dead-instruction flags, live bitset, compacted positions, referenced labels, used registers. */
	final deadOps:Array<Bool> = [];

	final liveRow:Array<Int> = [];
	final keptPositions:Array<Int> = [];
	final referencedLabels:Array<Bool> = [];
	final usedRegs:Array<Bool> = [];

	/** Bound callbacks for `HlRegisters.each`, avoiding per-function closure allocations. */
	var collectOp:(Int, Bool) -> Void = (_, _) -> {};
	var noteWrite:(Int, Bool) -> Void = (_, _) -> {};
	var markUsed:(Int, Bool) -> Void = (_, _) -> {};

	public function new() {
		collectOp = (register, written) -> {
			if (written)
				writtenReg = register;
			else
				readRegs.push(register);
		};
		noteWrite = (register, written) -> {
			if (written)
				writtenReg = register;
		};
		markUsed = (register, _) -> usedRegs[register] = true;
	}

	inline function blockEnd(block:Int, blocks:Int, length:Int):Int
		return block + 1 < blocks ? blockStarts[block + 1] : length;

	inline function addRange(register:Int, startPos:Int, endPos:Int):Void {
		if (pinned[register])
			return;
		var head = regHead[register];
		if (head >= 0 && endPos >= rangeStart[head]) {
			if (startPos < rangeStart[head])
				rangeStart[head] = startPos;
			if (endPos > rangeEnd[head])
				rangeEnd[head] = endPos;
		} else {
			var id = rangeStart.length;
			rangeStart.push(startPos);
			rangeEnd.push(endPos);
			rangeNext.push(head);
			regHead[register] = id;
		}
	}

	inline function noteDef(register:Int, defPos:Int, blockStartPos:Int, isThrown:Bool):Void {
		if (pinned[register] || isThrown)
			return;
		var head = regHead[register];
		if (head >= 0 && rangeStart[head] == blockStartPos)
			rangeStart[head] = defPos;
		else
			addRange(register, defPos, defPos + 1);
	}

	function intervalsDisjoint(head:Int, slot:Int):Bool {
		var slotList = slotIntervals[slot];
		var firstStart = rangeStart[head];
		var cursor = slotCursor[slot], slen = slotList.length;
		while (cursor < slen && slotList[cursor + 1] <= firstStart)
			cursor += 2;
		slotCursor[slot] = cursor;
		var node = head, i = cursor;
		while (node >= 0 && i < slen) {
			var rs = rangeStart[node], re = rangeEnd[node];
			var ss = slotList[i], se = slotList[i + 1];
			if (re <= ss)
				node = rangeNext[node];
			else if (se <= rs)
				i += 2;
			else
				return false;
		}
		return true;
	}

	function assignToSlot(head:Int, slot:Int):Void {
		var slotList = slotIntervals[slot];
		var firstStart = rangeStart[head];
		if (slotEnd[slot] <= firstStart) {
			var node = head, lastEnd = slotEnd[slot];
			if (slotList.length > 0 && lastEnd == firstStart) {
				slotList[slotList.length - 1] = rangeEnd[node];
				lastEnd = rangeEnd[node];
				node = rangeNext[node];
			}
			while (node >= 0) {
				slotList.push(rangeStart[node]);
				lastEnd = rangeEnd[node];
				slotList.push(lastEnd);
				node = rangeNext[node];
			}
			slotEnd[slot] = lastEnd;
			return;
		}
		// Advance cursor past expired intervals (se <= firstStart) and merge only the active suffix.
		var cursor = slotCursor[slot], slen = slotList.length;
		while (cursor < slen && slotList[cursor + 1] <= firstStart)
			cursor += 2;
		slotCursor[slot] = cursor;
		mergedScratch.truncate(0);
		var node = head, i = cursor;
		while (node >= 0 || i < slen) {
			var s:Int, e:Int;
			if (i >= slen || (node >= 0 && rangeStart[node] <= slotList[i])) {
				s = rangeStart[node];
				e = rangeEnd[node];
				node = rangeNext[node];
			} else {
				s = slotList[i];
				e = slotList[i + 1];
				i += 2;
			}
			var mlen = mergedScratch.length;
			if (mlen > 0 && mergedScratch[mlen - 1] >= s) {
				if (e > mergedScratch[mlen - 1])
					mergedScratch[mlen - 1] = e;
			} else {
				mergedScratch.push(s);
				mergedScratch.push(e);
			}
		}
		// Drop expired prefix [0, cursor) since `firstStart` is non-decreasing across `order`.
		slotList.resize(mergedScratch.length);
		for (k in 0...mergedScratch.length)
			slotList[k] = mergedScratch[k];
		slotCursor[slot] = 0;
		slotEnd[slot] = slotList.length > 0 ? slotList[slotList.length - 1] : -1;
	}

	/** Renames the registers of `body` in place and returns the types of the registers that remain. */
	public function run(body:HlBodyBuilder, registerTypes:Array<Int>, argumentCount:Int):Array<Int> {
		var count = registerTypes.length;
		if (count <= argumentCount + 1)
			return registerTypes;
		fillFalse(pinned, count);
		for (index in 0...argumentCount)
			pinned[index] = true;
		var length = body.length;
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Ref)
				pinned[body.b[index]] = true;
		// Blocks: a block starts at the first instruction, at a label and after any jump or exit.
		var blocks = buildBlocks(body, length);
		// Most functions have no trap; only those need the handlers each block is protected by.
		var handlers = computeHandlers(body, blocks, length);
		if (hasTrap && handlers == null)
			return registerTypes;
		// Uses before definitions per block, then the live sets to a fixed point. Each set is a row of `words` words in one
		// array per kind, block after block.
		var words = (count + 31) >> 5;
		var arena = IrScratchArena.worker(),
			mark = arena.save(),
			liveIn = arena.alloc<Int>(blocks * words),
			liveOut = arena.alloc<Int>(blocks * words);
		computeLiveness(body, blocks, length, words, handlers, liveIn, liveOut, arena);
		// Exact live intervals built by walking blocks and instructions backwards (producing ascending lists per register).
		fill(regHead, count, -1);
		rangeStart.truncate(0);
		rangeEnd.truncate(0);
		rangeNext.truncate(0);
		var block = blocks;
		while (block-- > 0) {
			var start = blockStarts[block], end = blockEnd(block, blocks, length) - 1;
			var blockStartPos = start << 1, blockEndPos = (end + 1) << 1;
			var hasThrown = false;
			if (handlers != null && handlers[block].length > 0) {
				hasThrown = true;
				for (word in 0...words)
					thrown[word] = 0;
				for (handler in handlers[block]) {
					var from = handler * words;
					for (word in 0...words)
						thrown[word] |= liveIn.get(from + word);
				}
			}
			var base = block * words;
			for (word in 0...words) {
				var output = liveOut.get(base + word);
				if (output == 0)
					continue;
				var regBase = word << 5;
				while (output != 0) {
					var bit = trailingZeros(output);
					output &= output - 1;
					var register = regBase + bit;
					if (register < count)
						addRange(register, blockStartPos, blockEndPos);
				}
			}
			var index = end;
			while (index >= start) {
				writtenReg = -1;
				readRegs.truncate(0);
				HlRegisters.each(body, index, collectOp);
				var defPos = (index << 1) + 1;
				if (writtenReg >= 0) {
					var isThrown = hasThrown && (thrown[writtenReg >> 5] & (1 << (writtenReg & 31))) != 0;
					noteDef(writtenReg, defPos, blockStartPos, isThrown);
				}
				for (k in 0...readRegs.length)
					addRange(readRegs[k], blockStartPos, defPos);
				index--;
			}
		}
		IrScratchArena.release(arena, mark);
		// Linear scan per type with exact interval overlap checks: registers are scanned by their earliest start position,
		// then by number.
		var posLimit = length << 1;
		fill(firstCounts, posLimit, 0);
		var scanned = 0;
		for (register in 0...count) {
			var head = regHead[register];
			if (!pinned[register] && head >= 0) {
				firstCounts[rangeStart[head]]++;
				scanned++;
			}
		}
		var placed = 0;
		for (pos in 0...posLimit) {
			var registers = firstCounts[pos];
			firstCounts[pos] = placed;
			placed += registers;
		}
		fill(order, scanned, 0);
		for (register in 0...count) {
			var head = regHead[register];
			if (!pinned[register] && head >= 0)
				order[firstCounts[rangeStart[head]]++] = register;
		}
		fill(mapping, count, -1);
		var types = this.types;
		types.truncate(0);
		for (register in 0...argumentCount) {
			mapping[register] = types.length;
			types.push(registerTypes[register]);
		}
		for (register in argumentCount...count)
			if (pinned[register]) {
				mapping[register] = types.length;
				types.push(registerTypes[register]);
			}
		// `slotEnd` and `slotIntervals` run beside `types`; argument and pinned registers' slots are never shared.
		slotEnd.truncate(0);
		slotEnd.resize(types.length);
		slotCursor.resize(types.length);
		for (i in 0...types.length) {
			slotEnd[i] = -1;
			slotCursor[i] = 0;
		}
		while (slotIntervals.length < types.length)
			slotIntervals.push([]);
		for (i in 0...types.length)
			slotIntervals[i].truncate(0);
		for (type in typesWithSlots) {
			var slots = slotsByType.get(type);
			if (slots != null)
				slots.truncate(0);
		}
		typesWithSlots.truncate(0);
		fill(moveHead, count, -1);
		moveTarget.truncate(0);
		moveNext.truncate(0);
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Move) {
				var dst = body.a[index], src = body.b[index];
				if (dst != src && registerTypes[dst] == registerTypes[src]) {
					if (!pinned[src]) {
						moveTarget.push(src);
						moveNext.push(moveHead[dst]);
						moveHead[dst] = moveTarget.length - 1;
					}
					if (!pinned[dst]) {
						moveTarget.push(dst);
						moveNext.push(moveHead[src]);
						moveHead[src] = moveTarget.length - 1;
					}
				}
			}
		for (register in order) {
			var head = regHead[register], firstStart = rangeStart[head];
			var type = registerTypes[register], slots = slotsByType.get(type), chosen = -1;
			if (slots == null) {
				slots = [];
				slotsByType.set(type, slots);
			}
			if (slots.length == 0)
				typesWithSlots.push(type);
			// Coalescing preference: share a copy partner's already-assigned slot when live intervals are disjoint,
			// turning `Move(dst, src)` into a removable self-move `Move(r, r)`.
			var edge = moveHead[register];
			while (edge >= 0) {
				var partner = moveTarget[edge];
				var preferred = mapping[partner];
				if (preferred >= 0 && (slotEnd[preferred] <= firstStart || intervalsDisjoint(head, preferred))) {
					chosen = preferred;
					break;
				}
				edge = moveNext[edge];
			}
			// Fast path: reuse a slot whose live ranges all end at or before `firstStart`.
			if (chosen < 0)
				for (slot in slots)
					if (slotEnd[slot] <= firstStart) {
						chosen = slot;
						break;
					}
			// Exact-hole path: reuse a slot whose intervals are disjoint from `register`'s intervals.
			if (chosen < 0)
				for (slot in slots)
					if (intervalsDisjoint(head, slot)) {
						chosen = slot;
						break;
					}
			if (chosen < 0) {
				chosen = types.length;
				types.push(type);
				slotEnd.push(-1);
				slotCursor.push(0);
				if (slotIntervals.length <= chosen)
					slotIntervals.push([]);
				else
					slotIntervals[chosen].truncate(0);
				slots.push(chosen);
			}
			assignToSlot(head, chosen);
			mapping[register] = chosen;
		}
		var identity = types.length == count;
		if (identity)
			for (register in 0...count)
				if (mapping[register] >= 0 && mapping[register] != register) {
					identity = false;
					break;
				}
		if (identity)
			return registerTypes;
		// A register no instruction names keeps no slot; nothing refers to it.
		for (index in 0...length)
			HlRegisters.renameInPlace(body, index, mapping);
		return types.copy();
	}

	var hasTrap = false;

	function buildBlocks(body:HlBodyBuilder, length:Int):Int {
		labels.truncate(0);
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Label) {
				var id = body.a[index];
				while (labels.length <= id)
					labels.push(-1);
				labels[id] = index;
			}
		fillFalse(starts, length + 1);
		starts[0] = true;
		for (index in 0...length) {
			var op:HlOp = body.opcodes[index];
			if (op == HlOp.Label)
				starts[index] = true;
			if (HlBody.jumpsOp(op) || exits(op))
				starts[index + 1] = true;
		}
		blockStarts.truncate(0);
		blockOf.truncate(0);
		for (index in 0...length) {
			if (starts[index])
				blockStarts.push(index);
			blockOf.push(blockStarts.length - 1);
		}
		var blocks = blockStarts.length;
		successorStart.truncate(0);
		successors.truncate(0);
		for (block in 0...blocks) {
			var end = blockEnd(block, blocks, length) - 1, op:HlOp = body.opcodes[end];
			successorStart.push(successors.length);
			if (op == HlOp.Switch) {
				var start = body.c[end], targetCount = body.d[end];
				for (i in 0...targetCount)
					addSuccessor(block, blockOf[labels[body.pool[start + i]]]);
			} else {
				var target = HlBody.jumpTargetOf(op, body.a[end], body.b[end], body.c[end]);
				if (target >= 0)
					addSuccessor(block, blockOf[labels[target]]);
			}
			var falls = op != HlOp.Jump && !exits(op);
			if (falls && block + 1 < blocks)
				successors.push(block + 1);
		}
		successorStart.push(successors.length);
		return blocks;
	}

	function computeHandlers(body:HlBodyBuilder, blocks:Int, length:Int):Null<Array<Array<Int>>> {
		hasTrap = false;
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Trap) {
				hasTrap = true;
				return activeHandlers(body, blocks, length);
			}
		return null;
	}

	/** The registers live into and out of each block, a row of `words` words per block, into `liveIn` and `liveOut`. */
	function computeLiveness(body:HlBodyBuilder, blocks:Int, length:Int, words:Int,
			handlers:Null<Array<Array<Int>>>, liveIn:ArenaSlice<Int>, liveOut:ArenaSlice<Int>, arena:Arena):Void {
		var used = arena.alloc<Int>(blocks * words), defined = arena.alloc<Int>(blocks * words);
		used.fill(0);
		defined.fill(0);
		liveIn.fill(0);
		liveOut.fill(0);
		fill(thrown, words, 0);
		for (block in 0...blocks) {
			var base = block * words;
			for (index in blockStarts[block]...blockEnd(block, blocks, length)) {
				writtenReg = -1;
				readRegs.truncate(0);
				HlRegisters.each(body, index, collectOp);
				for (k in 0...readRegs.length) {
					var register = readRegs[k], word = base + (register >> 5), bit = 1 << (register & 31);
					if (defined.get(word) & bit == 0)
						used.set(word, used.get(word) | bit);
				}
				if (writtenReg >= 0) {
					var word = base + (writtenReg >> 5);
					defined.set(word, defined.get(word) | (1 << (writtenReg & 31)));
				}
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			var block = blocks;
			while (block-- > 0) {
				var base = block * words;
				for (edge in successorStart[block]...successorStart[block + 1]) {
					var from = successors[edge] * words;
					for (word in 0...words)
						liveOut.set(base + word, liveOut.get(base + word) | liveIn.get(from + word));
				}
				for (word in 0...words)
					thrown[word] = 0;
				// What a handler protecting this block reads is live from its first instruction to its last.
				if (handlers != null)
					for (handler in handlers[block]) {
						var from = handler * words;
						for (word in 0...words) {
							liveOut.set(base + word, liveOut.get(base + word) | liveIn.get(from + word));
							thrown[word] |= liveIn.get(from + word);
						}
					}
				for (word in 0...words) {
					var at = base + word, next = used.get(at) | (liveOut.get(at) & ~defined.get(at)) | thrown[word];
					if (next != liveIn.get(at)) {
						liveIn.set(at, next);
						changed = true;
					}
				}
			}
		}
	}

	/**
	 * Post-allocation cleanup for release functions:
	 * 1. Removes no-op self-moves (`Move(r, r)`),
	 * 2. Removes dead pure definitions (`LoadInt`, `LoadFloat`, `LoadBool`, `LoadNull`, `LoadString`, `LoadType`, `Move`)
	 *    left behind by fused null/bool jumps, `foldIncrements`, or dead copies, using exact CFG/trap-aware liveness,
	 * 3. Removes fall-through `Jump(L)` instructions that land directly on `Label(L)` and any labels made unreferenced,
	 * 4. Compacts `debugLocations`, `assignments`, and any non-argument registers that are no longer referenced.
	 */
	public function cleanup(body:HlBodyBuilder, registerTypes:Array<Int>, argumentCount:Int,
			debugLocations:Array<compiler.backend.hl.HlFunction.HlDebugLocation>,
			assignments:Null<Array<Int>>, i32Type:Int = -1,
			i64Type:Int = -1):Array<Int> {
		var length = body.length;
		if (length == 0)
			return registerTypes;
		var count = registerTypes.length;
		fillFalse(pinned, count);
		for (index in 0...length)
			if (body.opcodes[index] == HlOp.Ref)
				pinned[body.b[index]] = true;
		var blocks = buildBlocks(body, length);
		var handlers = computeHandlers(body, blocks, length);
		fillFalse(deadOps, length);
		var anyDead = false;
		if (hasTrap && handlers == null) {
			for (index in 0...length)
				if (body.opcodes[index] == HlOp.Move && body.a[index] == body.b[index]) {
					deadOps[index] = true;
					anyDead = true;
				}
		} else {
			var words = (count + 31) >> 5;
			var arena = IrScratchArena.worker(),
				mark = arena.save(),
				liveIn = arena.alloc<Int>(blocks * words),
				liveOut = arena.alloc<Int>(blocks * words);
			computeLiveness(body, blocks, length, words, handlers, liveIn, liveOut, arena);
			fill(liveRow, words, 0);
			var block = blocks;
			while (block-- > 0) {
				var start = blockStarts[block], end = blockEnd(block, blocks, length) - 1;
				var base = block * words;
				var hasThrown = false;
				if (handlers != null && handlers[block].length > 0) {
					hasThrown = true;
					for (word in 0...words)
						thrown[word] = 0;
					for (handler in handlers[block]) {
						var from = handler * words;
						for (word in 0...words)
							thrown[word] |= liveIn.get(from + word);
					}
				}
				for (word in 0...words)
					liveRow[word] = liveOut.get(base + word) | (hasThrown ? thrown[word] : 0);
				var index = end;
				while (index >= start) {
					var op:HlOp = body.opcodes[index];
					if (op == HlOp.Move && body.a[index] == body.b[index]) {
						deadOps[index] = true;
						anyDead = true;
						index--;
						continue;
					}
					if (isPureDef(op)) {
						var dst = body.a[index], word = dst >> 5, bit = 1 << (dst & 31);
						if (!pinned[dst] && (liveRow[word] & bit) == 0) {
							deadOps[index] = true;
							anyDead = true;
							index--;
							continue;
						}
					}
					writtenReg = -1;
					readRegs.truncate(0);
					HlRegisters.each(body, index, collectOp);
					if (writtenReg >= 0) {
						var word = writtenReg >> 5, bit = 1 << (writtenReg & 31);
						if (!hasThrown || (thrown[word] & bit) == 0)
							liveRow[word] &= ~bit;
					}
					for (k in 0...readRegs.length) {
						var reg = readRegs[k];
						liveRow[reg >> 5] |= 1 << (reg & 31);
					}
					index--;
				}
			}
			IrScratchArena.release(arena, mark);
		}
		// Remove fall-through jumps (unconditional or pure conditional) to an immediately following label (skipping dead
		// ops and adjacent labels). Walking backwards collapses dead comparison diamonds whose `LoadBool` branches and
		// inner `Jump` were dropped above. HashLink's JIT (`jit_regs.c`) emits `PHI_NEXT` moves after a `JCOND`, so a
		// zero-offset conditional jump would skip fall-through phi moves into a following loop header or merge block; if
		// a potentially side-effecting comparison jump (`__compare`) would become zero-offset, keep one dead spacer op.
		var droppedJump = false;
		var index = length;
		while (index-- > 0) {
			if (deadOps[index])
				continue;
			var op:HlOp = body.opcodes[index];
			if (op == HlOp.Switch || op == HlOp.Trap)
				continue;
			var target = HlBody.jumpTargetOf(op, body.a[index], body.b[index], body.c[index]);
			if (target < 0)
				continue;
			var next = index + 1, landsOnTarget = false;
			while (next < length) {
				if (deadOps[next]) {
					next++;
					continue;
				}
				if (body.opcodes[next] == HlOp.Label) {
					if (body.a[next] == target) {
						landsOnTarget = true;
						break;
					}
					next++;
					continue;
				}
				break;
			}
			if (!landsOnTarget)
				continue;
			if (isPureFallthroughJump(op, body.a[index], body.b[index], registerTypes, i32Type, i64Type)) {
				deadOps[index] = true;
				anyDead = true;
				droppedJump = true;
			} else {
				var keptSpacer = -1;
				for (k in index + 1...next) {
					if (!deadOps[k])
						continue;
					var kop:HlOp = body.opcodes[k];
					if (kop == HlOp.Label)
						continue;
					if (!HlBody.jumpsOp(kop)) {
						keptSpacer = k;
						break;
					}
					if (keptSpacer < 0)
						keptSpacer = k;
				}
				if (keptSpacer >= 0)
					deadOps[keptSpacer] = false;
			}
		}
		if (droppedJump && labels.length > 0) {
			fillFalse(referencedLabels, labels.length);
			for (index in 0...length) {
				if (deadOps[index])
					continue;
				var op:HlOp = body.opcodes[index];
				if (op == HlOp.Switch) {
					var start = body.c[index], targetCount = body.d[index];
					for (i in 0...targetCount) {
						var id = body.pool[start + i];
						if (id >= 0 && id < referencedLabels.length)
							referencedLabels[id] = true;
					}
				} else {
					var target = HlBody.jumpTargetOf(op, body.a[index], body.b[index], body.c[index]);
					if (target >= 0 && target < referencedLabels.length)
						referencedLabels[target] = true;
				}
			}
			for (index in 0...length)
				if (!deadOps[index] && body.opcodes[index] == HlOp.Label) {
					var id = body.a[index];
					if (id < referencedLabels.length && !referencedLabels[id])
						deadOps[index] = true;
				}
		}
		if (!anyDead)
			return registerTypes;
		var located = debugLocations.length == length, kept = 0;
		keptPositions.truncate(0);
		for (index in 0...length) {
			keptPositions.push(kept);
			if (deadOps[index])
				continue;
			if (kept != index)
				body.copyRow(kept, index);
			if (located)
				debugLocations[kept] = debugLocations[index];
			kept++;
		}
		keptPositions.push(kept);
		body.truncate(kept);
		if (located)
			debugLocations.truncate(kept);
		if (assignments != null) {
			var at = 0;
			while (at < assignments.length) {
				var pos = assignments[at + 1];
				if (pos >= 0)
					assignments[at + 1] = keptPositions[pos];
				var scopeEnd = assignments[at + 2];
				if (scopeEnd >= 0)
					assignments[at + 2] = keptPositions[scopeEnd];
				at += 3;
			}
		}
		// Compact away any non-argument registers that have no remaining uses or definitions.
		fillFalse(usedRegs, count);
		for (reg in 0...argumentCount)
			usedRegs[reg] = true;
		for (index in 0...kept)
			HlRegisters.each(body, index, markUsed);
		var allUsed = true;
		for (reg in argumentCount...count)
			if (!usedRegs[reg]) {
				allUsed = false;
				break;
			}
		if (allUsed)
			return registerTypes;
		fill(mapping, count, -1);
		var nextTypes = this.types;
		nextTypes.truncate(0);
		for (reg in 0...count)
			if (usedRegs[reg]) {
				mapping[reg] = nextTypes.length;
				nextTypes.push(registerTypes[reg]);
			}
		for (index in 0...kept)
			HlRegisters.renameInPlace(body, index, mapping);
		return nextTypes.copy();
	}

	static inline function isPureDef(op:HlOp):Bool
		return switch op {
			case HlOp.LoadInt, HlOp.LoadFloat, HlOp.LoadString, HlOp.LoadBool, HlOp.LoadNull, HlOp.LoadType,
				HlOp.Move: true;
			default: false;
		};

	static inline function isPureFallthroughJump(op:HlOp, regA:Int, regB:Int, registerTypes:Array<Int>, i32Type:Int,
			i64Type:Int):Bool
		return switch op {
			case HlOp.Jump, HlOp.JumpNull, HlOp.JumpNotNull, HlOp.JumpTrue, HlOp.JumpFalse, HlOp.JumpUnsignedLess,
				HlOp.JumpUnsignedGreaterOrEqual, HlOp.JumpNotLess, HlOp.JumpNotGreaterOrEqual:
				true;
			case HlOp.JumpSignedLess, HlOp.JumpSignedLessOrEqual, HlOp.JumpSignedGreater,
				HlOp.JumpSignedGreaterOrEqual, HlOp.JumpEqual, HlOp.JumpNotEqual:
				i32Type >= 0 && (registerTypes[regA] == i32Type || registerTypes[regA] == i64Type)
					&& (registerTypes[regB] == i32Type || registerTypes[regB] == i64Type);
			default:
				false;
		};

	/**
	 * Rewrites `r = r + one` and `r = r - one` in `body`, whose registers are allocated, to `Incr r` and `Decr r`: a value and the
	 * value it is computed from share a register when the first dies where the second is defined. `one` holds the constant
	 * `oneInt` (an index into the integer pool): written once, by loading it, or loaded with it earlier in the same block and
	 * not written since. Only registers of type `i32Type` or `i64Type` are rewritten.
	 */
	public function foldIncrements(body:HlBodyBuilder, registerTypes:Array<Int>, argumentCount:Int,
			i32Type:Int, i64Type:Int, oneInt:Int):Void {
		var length = body.length;
		if (length < 2)
			return;
		var candidate = false;
		for (index in 0...length) {
			var op:HlOp = body.opcodes[index];
			if ((op == HlOp.Add || op == HlOp.Sub)
				&& (body.a[index] == body.b[index] || (op == HlOp.Add && body.a[index] == body.c[index]))) {
				candidate = true;
				break;
			}
		}
		if (!candidate)
			return;
		var count = registerTypes.length;
		fill(writeCounts, count, 0);
		fillFalse(writtenOnceWithOne, count);
		for (index in 0...length) {
			var op:HlOp = body.opcodes[index];
			if (op == HlOp.Ref)
				writeCounts[body.b[index]] += 2;
			writtenReg = -1;
			HlRegisters.each(body, index, noteWrite);
			var register = writtenReg;
			if (register >= 0) {
				writeCounts[register]++;
				writtenOnceWithOne[register] = op == HlOp.LoadInt && body.b[index] == oneInt
					&& register >= argumentCount;
			}
		}
		for (register in 0...count)
			if (writeCounts[register] != 1)
				writtenOnceWithOne[register] = false;
		// A label starts a block: what an earlier block loaded is not known to hold there.
		fill(oneInBlock, count, -1);
		var block = 0;
		for (index in 0...length) {
			var op:HlOp = body.opcodes[index];
			if (op == HlOp.Label) {
				block++;
				continue;
			}
			if (op == HlOp.Add || op == HlOp.Sub) {
				var target = body.a[index], left = body.b[index], right = body.c[index], type = registerTypes[target];
				if ((type == i32Type || type == i64Type)
					&& ((target == left && holdsOne(right, block))
					|| (op == HlOp.Add && target == right && holdsOne(left, block)))) {
					body.opcodes[index] = op == HlOp.Add ? HlOp.Incr : HlOp.Decr;
					body.b[index] = 0;
					body.c[index] = 0;
					oneInBlock[target] = -1;
					continue;
				}
			}
			if (op == HlOp.LoadInt)
				oneInBlock[body.a[index]] = body.b[index] == oneInt ? block : -1;
			else {
				if (op == HlOp.Ref)
					oneInBlock[body.b[index]] = -1;
				writtenReg = -1;
				HlRegisters.each(body, index, noteWrite);
				if (writtenReg >= 0)
					oneInBlock[writtenReg] = -1;
			}
		}
	}

	inline function holdsOne(register:Int, block:Int):Bool
		return writtenOnceWithOne[register] || oneInBlock[register] == block;

	/** Sets `values` to `count` copies of `value`, keeping its storage. */
	static function fill(values:Array<Int>, count:Int, value:Int):Void {
		values.resize(count);
		for (index in 0...count)
			values[index] = value;
	}

	static function fillFalse(values:Array<Bool>, count:Int):Void {
		values.resize(count);
		for (index in 0...count)
			values[index] = false;
	}

	/** Adds an edge from `block`, whose edges are the last ones added, unless it has it already. */
	function addSuccessor(block:Int, target:Int):Void {
		for (edge in successorStart[block]...successors.length)
			if (successors[edge] == target)
				return;
		successors.push(target);
	}

	/**
	 * Per block, the handler blocks of the traps active at any of its instructions: a trap is active from its `Trap` to the
	 * `EndTrap` that closes it, along every path, and its handler is entered with the traps that were active before it. Null when
	 * two paths reach a block with different traps active, which the lowering does not produce; the function is then left as it is.
	 */
	function activeHandlers(body:HlBodyBuilder, blocks:Int, length:Int):Null<Array<Array<Int>>> {
		var handlers:Array<Array<Int>> = [for (_ in 0...blocks) []],
			entry:Array<Null<Array<Int>>> = [for (_ in 0...blocks) null],
			work = [0],
			consistent = true;
		entry[0] = [];
		function reach(block:Int, stack:Array<Int>):Void {
			var known = entry[block];
			if (known == null) {
				entry[block] = stack.copy();
				work.push(block);
			} else if (known.length != stack.length) {
				consistent = false;
			} else
				for (index in 0...stack.length)
					if (known[index] != stack[index])
						consistent = false;
		}
		while (consistent) {
			var next = work.pop();
			if (next == null)
				break;
			// A block is queued once its entry stack is known (`reach`).
			var block:Int = next,
				known = entry[block],
				stack = known == null ? [] : known.copy(),
				active = handlers[block],
				handlerEdge = -1;
			for (index in blockStarts[block]...blockEnd(block, blocks, length)) {
				for (handler in stack)
					if (active.indexOf(handler) < 0)
						active.push(handler);
				var op:HlOp = body.opcodes[index];
				if (op == HlOp.Trap) {
					handlerEdge = blockOf[labels[body.b[index]]];
					reach(handlerEdge, stack);
					stack.push(handlerEdge);
				} else if (op == HlOp.EndTrap) {
					if (stack.length == 0)
						return null;
					stack.pop();
				}
			}
			for (edge in successorStart[block]...successorStart[block + 1])
				if (successors[edge] != handlerEdge)
					reach(successors[edge], stack);
		}
		return consistent ? handlers : null;
	}

	static function exits(op:HlOp):Bool
		return op == HlOp.Return || op == HlOp.Throw || op == HlOp.Rethrow;

	static inline function trailingZeros(v:Int):Int {
		var bit = 0;
		if ((v & 0xFFFF) == 0) {
			v >>>= 16;
			bit += 16;
		}
		if ((v & 0xFF) == 0) {
			v >>>= 8;
			bit += 8;
		}
		if ((v & 0xF) == 0) {
			v >>>= 4;
			bit += 4;
		}
		if ((v & 0x3) == 0) {
			v >>>= 2;
			bit += 2;
		}
		if ((v & 0x1) == 0)
			bit += 1;
		return bit;
	}
}
