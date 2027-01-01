package compiler.backend.hl.lower;

import compiler.core.InternalError;
import compiler.ir.IrPosition;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;
import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.HlFunction.HlDebugLocation;
import compiler.ir.Ir.IrType;
import compiler.backend.hl.lower.HlLower;

/** Block layout, phi moves, comparisons, jumps and debug locations. */
@:allow(compiler.backend.hl.lower)
class HlControlFlowLower {
	/**
	 * Removes the labels no jump or trap names. HashLink needs a label only where control lands by a jump, and every label written is an
	 * instruction the VM compiles at load; a block reached by falling through needs none. Debug locations and the positions of
	 * debug assignments follow the instructions that stay.
	 */
	static function dropUnreferencedLabels(lower:HlLower, instructions:HlBodyBuilder,
			debugLocations:Array<HlDebugLocation>,
			assignments:Null<Array<Int>>, inlinePositions:Array<Int>):Void {
		var referenced = lower.scratch.referencedLabels;
		referenced.clear();
		var length = instructions.length;
		for (index in 0...length) {
			var op:HlOp = instructions.opcodes[index];
			if (op == HlOp.Switch) {
				var start = instructions.c[index], count = instructions.d[index];
				for (i in 0...count)
					referenced.add(instructions.pool[start + i]);
			} else {
				var target = HlBody.jumpTargetOf(op, instructions.a[index], instructions.b[index],
					instructions.c[index]);
				if (target >= 0)
					referenced.add(target);
			}
		}
		var located = debugLocations.length == length, kept = 0, positions = lower.scratch.keptPositions;
		positions.truncate(0);
		for (index in 0...length) {
			positions.push(kept);
			if (instructions.opcodes[index] == HlOp.Label && !referenced.has(instructions.a[index]))
				continue;
			if (kept != index)
				instructions.copyRow(kept, index);
			if (located)
				debugLocations[kept] = debugLocations[index];
			kept++;
		}
		if (kept == length)
			return;
		positions.push(kept);
		var at = 1;
		while (at < inlinePositions.length) {
			var pos = inlinePositions[at];
			if (pos >= 0)
				inlinePositions[at] = positions[pos];
			at += 3;
		}
		instructions.truncate(kept);
		if (located)
			debugLocations.truncate(kept);
		if (assignments != null) {
			var at = 0;
			while (at < assignments.length) {
				var pos = assignments[at + 1];
				if (pos >= 0)
					assignments[at + 1] = positions[pos];
				var scopeEnd = assignments[at + 2];
				if (scopeEnd >= 0)
					assignments[at + 2] = positions[scopeEnd];
				at += 3;
			}
		}
	}

	static function appendDebugLocations(lower:HlLower, output:Array<HlDebugLocation>, count:Int,
			position:IrPosition):Void
		for (_ in 0...count)
			output.push(debugLocation(lower, position));

	static function debugLocation(lower:HlLower, position:IrPosition):HlDebugLocation {
		if (position.toInt() == lower.lastPosition)
			return lower.lastLocation;
		var location = position.located() ? HlDebugLocation.of(position) : position.isInlined()
			? HlLower.generatedDebugLocation.inFramesOf(position) : HlLower.generatedDebugLocation;
		lower.lastPosition = position.toInt();
		lower.lastLocation = location;
		return location;
	}

	/**
	 * Fills the scratch's located runs from `locations`: each run of opcodes sharing a location with a byte range, last first,
	 * so a binding's scope end is found by reading integers and each location is read once.
	 */
	static function collectLocatedRuns(lower:HlLower, locations:Array<HlDebugLocation>):Void {
		var ends = lower.scratch.locatedRunEnds,
			anchors = lower.scratch.locatedRunAnchors,
			starts = lower.scratch.locatedRunStarts,
			index = locations.length - 1;
		ends.truncate(0);
		anchors.truncate(0);
		starts.truncate(0);
		while (index >= 0) {
			var location = locations[index], end = index;
			while (index > 0 && locations[index - 1] == location)
				index--;
			index--;
			var start = location.start;
			if (start >= 0) {
				ends.push(end);
				anchors.push(location.anchor);
				starts.push(start);
			}
		}
	}

	/**
		The scope ends after the last location inside the binding's source range at or
		after `position`. That is the binding's overall last in-range location when
		it falls at or after `position`, so it is found once per scope, not once per
		assignment.
	 **/
	static function scopeEndPosition(lower:HlLower, binding:Int, position:Int, instructionCount:Int,
			lastByScope:Array<Int>):Int {
		var body = lower.requireBody();
		// Per binding, as a function's assignments of a variable share it: -2 until it is found.
		var lastInScope = lastByScope[binding];
		if (lastInScope == -2) {
			lastInScope = -1;
			// Offsets of one anchor compare as the file's do; a location of another declaration is outside a binding of this one.
			var start = body.bindingScopeStart(binding),
				end = body.bindingScopeEnd(binding),
				anchor = body.bindingAnchor(binding),
				anchors = lower.scratch.locatedRunAnchors,
				starts = lower.scratch.locatedRunStarts;
			for (run in 0...starts.length) {
				var at = starts[run];
				if (anchors[run] == anchor && at >= start && at < end) {
					lastInScope = lower.scratch.locatedRunEnds[run];
					break;
				}
			}
			lastByScope[binding] = lastInScope;
		}
		var end = (lastInScope >= position ? lastInScope : position) + 1;
		return end >= instructionCount ? -1 : end;
	}

	static function blockPosition(body:IrBody, block:Int):IrPosition {
		var first = body.firstRow(block);
		if (first >= 0)
			return body.position(first);
		return IrPosition.generated("empty-hl-block");
	}

	/**
		HashLink traps are lexical in the bytecode stream. CFG block identifiers are
		allocation details, so lay each protected region out before its handler and
		its continuation regardless of block creation order.
	 **/
	static function layOut(lower:HlLower):Array<Int> {
		var body = lower.requireBody();
		var size = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= size)
				size = body.blockId(block) + 1;
		var byId = compiler.ir.IrPassScratch.filledInts(lower.scratch.blocksById, size, -1),
			layout = lower.scratch.layout;
		for (block in 0...body.blockCount())
			byId[body.blockId(block)] = block;
		lower.scratch.laidOut.clear();
		layout.truncate(0);
		appendReversePostorder(lower, body.blockId(0));
		for (block in 0...body.blockCount())
			if (!lower.scratch.laidOut.has(body.blockId(block)) && body.firstRow(block) >= 0)
				appendReversePostorder(lower, body.blockId(block));
		// A block with neither instructions nor a terminator writes nothing.
		var kept = 0;
		for (block in layout)
			if (body.firstRow(block) >= 0)
				layout[kept++] = block;
		layout.resize(kept);
		var positions = compiler.ir.IrPassScratch.filledInts(lower.scratch.layoutPositions, size, -1);
		for (index in 0...kept)
			positions[body.blockId(layout[index])] = index;
		return layout;
	}

	static function appendReversePostorder(lower:HlLower, entry:Int):Void {
		var postorder = lower.scratch.postorder;
		postorder.truncate(0);
		visitPostorder(lower, entry);
		var index = postorder.length;
		while (index > 0) {
			index--;
			lower.scratch.layout.push(postorder[index]);
		}
	}

	/**
	 * Depth first from `id` over the blocks not laid out yet. Each block on the walk's stack has a run of children in
	 * `children`, from the end of the run below it to `stackEnd`, of which `stackNext` is the next to visit.
	 */
	static function visitPostorder(lower:HlLower, id:Int):Void {
		var byId = lower.scratch.blocksById, laidOut = lower.scratch.laidOut;
		if (id < 0 || id >= byId.length || byId[id] < 0 || !laidOut.add(id))
			return;
		var stackBlocks = lower.scratch.stackBlocks,
			stackNext = lower.scratch.stackNext,
			stackEnd = lower.scratch.stackEnd,
			children = lower.scratch.children;
		stackBlocks.truncate(0);
		stackNext.truncate(0);
		stackEnd.truncate(0);
		children.truncate(0);
		pushPostorder(lower, id);
		while (stackBlocks.length > 0) {
			var top = stackBlocks.length - 1;
			if (stackNext[top] < stackEnd[top]) {
				var child = children[stackNext[top]];
				stackNext[top]++;
				if (child >= 0 && child < byId.length && byId[child] >= 0 && laidOut.add(child))
					pushPostorder(lower, child);
			} else {
				lower.scratch.postorder.push(byId[stackBlocks[top]]);
				children.resize(top > 0 ? stackEnd[top - 1] : 0);
				stackBlocks.pop();
				stackNext.pop();
				stackEnd.pop();
			}
		}
	}

	/** Puts block `id` on the walk's stack, with its children (`visitPostorder`). */
	static function pushPostorder(lower:HlLower, id:Int):Void {
		var body = lower.requireBody();
		var children = lower.scratch.children;
		lower.scratch.stackBlocks.push(id);
		lower.scratch.stackNext.push(children.length);
		appendPostorderChildren(body, lower.scratch.blocksById[id], children);
		lower.scratch.stackEnd.push(children.length);
	}

	static function appendPostorderChildren(body:IrBody, block:Int, children:Array<Int>):Void {
		var catchBlock = -1, afterBlock = -1, terminator = body.terminatorRow(block), row = body.firstRow(block);
		while (row >= 0 && row != terminator) {
			if (body.opcode(row) == IrOpcode.BeginTry) {
				catchBlock = body.auxInt(row, 0);
				afterBlock = body.auxInt(row, 1);
			}
			row = body.nextRow(row);
		}
		if (catchBlock >= 0) {
			// Visit structural exits first because reversal places the protected
			// body before its handler and the handler before the shared exit.
			children.push(afterBlock);
			children.push(catchBlock);
		}
		if (terminator >= 0)
			switch body.opcode(terminator) {
				case IrOpcode.Jump:
					children.push(body.aux(terminator));
				case IrOpcode.Branch:
					children.push(body.auxInt(terminator, 1));
					children.push(body.auxInt(terminator, 0));
				case IrOpcode.Switch:
					// Each successor once, the targets in order and then the default, pushed last first.
					var count = body.successorCount(terminator), index = count;
					while (index > 0) {
						index--;
						var target = body.successor(terminator, index), first = true;
						for (earlier in 0...index)
							if (body.successor(terminator, earlier) == target)
								first = false;
						if (first)
							children.push(target);
					}
				default:
			}
	}

	/**
	 * Groups the phi moves of `fn` by the block their edge leaves, in the order of the phis and of their inputs. Only an edge
	 * that is a jump can carry moves; a block whose moves go to more than one block has the target -2.
	 */
	static function groupPhiMoves(lower:HlLower):Void {
		var body = lower.requireBody();
		if (!body.mayContain(IrOpcode.Phi)) {
			compiler.ir.IrPassScratch.filledInts(lower.scratch.moveStart, lower.nextLabel, 0);
			compiler.ir.IrPassScratch.filledInts(lower.scratch.moveCount, lower.nextLabel, 0);
			compiler.ir.IrPassScratch.filledInts(lower.scratch.moveTarget, lower.nextLabel, -1);
			return;
		}
		var size = lower.nextLabel, total = 0;
		var phiRows:Array<Int> = [];
		var starts = compiler.ir.IrPassScratch.filledInts(lower.scratch.moveStart, size, 0),
			counts = compiler.ir.IrPassScratch.filledInts(lower.scratch.moveCount, size, 0),
			targets = compiler.ir.IrPassScratch.filledInts(lower.scratch.moveTarget, size, -1);
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					phiRows.push(row);
					for (input in 0...body.operandCount(row)) {
						var from = body.auxInt(row, input);
						if (from >= size) {
							size = from + 1;
							while (starts.length < size)
								starts.push(0);
							while (counts.length < size)
								counts.push(0);
							while (targets.length < size)
								targets.push(-1);
						}
						counts[from]++;
						total++;
						var target = targets[from];
						targets[from] = target == -1 || target == id ? id : -2;
					}
				}
				row = body.nextRow(row);
			}
		}
		var offset = 0;
		for (id in 0...size) {
			starts[id] = offset;
			offset += counts[id];
			counts[id] = 0;
		}
		var destinations = compiler.ir.IrPassScratch.filledInts(lower.scratch.moveDestinations, total, -1),
			sources = compiler.ir.IrPassScratch.filledInts(lower.scratch.moveSources, total, -1);
		for (row in phiRows)
			for (input in 0...body.operandCount(row)) {
				var from = body.auxInt(row, input), at = starts[from] + counts[from];
				destinations[at] = body.output(row);
				sources[at] = body.operand(row, input);
				counts[from]++;
			}
	}

	/** Whether the edge `from` to `to` has phi moves. */
	static function hasPhiMoves(lower:HlLower, from:Int, to:Int):Bool {
		if (from < 0 || from >= lower.scratch.moveCount.length || lower.scratch.moveCount[from] == 0)
			return false;
		var target = lower.scratch.moveTarget[from];
		return target == to || target == -2;
	}

	/**
	 * Writes the phi moves of the jump leaving `from`, which happen at once; `scratch.writtenValues` and `writtenPositions` are
	 * then the values written and where.
	 */
	static function emitPhiMoves(lower:HlLower, from:Int, registers:Array<Int>, registerTypes:Array<Int>,
			instructions:HlBodyBuilder):Void {
		if (lower.scratch.moveTarget[from] == -2)
			throw new InternalError("Phi elimination requires split critical edges");
		var writtenValues = lower.scratch.writtenValues,
			writtenPositions = lower.scratch.writtenPositions,
			destinations = lower.scratch.moveDestinations,
			sources = lower.scratch.moveSources,
			start = lower.scratch.moveStart[from],
			count = lower.scratch.moveCount[from];
		writtenValues.truncate(0);
		writtenPositions.truncate(0);
		if (count == 1) {
			var destination = HlSymbolLower.requireRegister(lower, IrValueId.of(destinations[start]), registers),
				source = HlSymbolLower.requireRegister(lower, IrValueId.of(sources[start]), registers);
			if (destination != source) {
				writtenValues.push(destinations[start]);
				writtenPositions.push(instructions.length);
				instructions.emit(HlOp.Move, destination, source);
			}
			return;
		}
		// A move is written once no move still to be written reads its destination, and a cycle of moves is broken by saving
		// one destination in a temporary and reading that instead.
		var pendingDestinations = lower.scratch.pendingDestinations,
			pendingSources = lower.scratch.pendingSources,
			pendingValues = lower.scratch.pendingValues;
		pendingDestinations.truncate(0);
		pendingSources.truncate(0);
		pendingValues.truncate(0);
		for (index in start...start + count) {
			var destination = HlSymbolLower.requireRegister(lower, IrValueId.of(destinations[index]), registers),
				source = HlSymbolLower.requireRegister(lower, IrValueId.of(sources[index]), registers);
			if (destination != source) {
				pendingDestinations.push(destination);
				pendingSources.push(source);
				pendingValues.push(destinations[index]);
			}
		}
		while (pendingDestinations.length > 0) {
			var ready = -1;
			for (index in 0...pendingDestinations.length) {
				var read = false;
				for (other in 0...pendingSources.length)
					if (pendingSources[other] == pendingDestinations[index]) {
						read = true;
						break;
					}
				if (!read) {
					ready = index;
					break;
				}
			}
			if (ready < 0) {
				var saved = pendingDestinations[0],
					temporary = HlSymbolLower.temporaryRegisterType(lower, registerTypes[saved], registerTypes);
				instructions.emit(HlOp.Move, temporary, saved);
				for (index in 0...pendingSources.length)
					if (pendingSources[index] == saved)
						pendingSources[index] = temporary;
				continue;
			}
			var destination = pendingDestinations[ready], source = pendingSources[ready];
			writtenValues.push(pendingValues[ready]);
			writtenPositions.push(instructions.length);
			instructions.emit(HlOp.Move, destination, source);
			for (index in ready...pendingDestinations.length - 1) {
				pendingDestinations[index] = pendingDestinations[index + 1];
				pendingSources[index] = pendingSources[index + 1];
				pendingValues[index] = pendingValues[index + 1];
			}
			pendingDestinations.pop();
			pendingSources.pop();
			pendingValues.pop();
		}
	}

	/** Records the pending fused comparison jump (without a target yet). */
	static function setFusedComparison(lower:HlLower, operation:Int, leftNull:Bool, rightNull:Bool, leftReg:Int,
			rightReg:Int,
			float:Bool):Void {
		lower.fusedPendingFloat = float;
		if (operation == 2 && (leftNull || rightNull)) {
			lower.fusedPendingOp = HlOp.JumpNull;
			lower.fusedPendingA = leftNull ? rightReg : leftReg;
			lower.fusedPendingB = 0;
		} else {
			lower.fusedPendingOp = switch operation {
				case 0: HlOp.JumpSignedLess;
				case 1: HlOp.JumpSignedLessOrEqual;
				default: HlOp.JumpEqual;
			};
			lower.fusedPendingA = leftReg;
			lower.fusedPendingB = rightReg;
		}
	}

	/** Emits the jump taken when a comparison holds to `target`. */
	static function emitComparisonJump(instructions:HlBodyBuilder, operation:Int, leftNull:Bool, rightNull:Bool,
			leftReg:Int, rightReg:Int, target:Int):Void {
		if (operation == 2 && (leftNull || rightNull)) {
			instructions.emit(HlOp.JumpNull, leftNull ? rightReg : leftReg, target);
			return;
		}
		var op:HlOp = switch operation {
			case 0: HlOp.JumpSignedLess;
			case 1: HlOp.JumpSignedLessOrEqual;
			default: HlOp.JumpEqual;
		};
		instructions.emit(op, leftReg, rightReg, target);
	}

	/**
	 * Emits the jump taken exactly when the fused comparison is not, to `target`. Floats (`float`) use the VM's "not" jumps,
	 * taken on NaN too; the VM compares those as floats only, so integers use the signed complements.
	 */
	static function emitComplementJump(instructions:HlBodyBuilder, op:HlOp, left:Int, right:Int, target:Int,
			float:Bool):Void
		switch op {
			case HlOp.JumpSignedLess:
				instructions.emit(float ? HlOp.JumpNotLess : HlOp.JumpSignedGreaterOrEqual, left, right, target);
			// !(left <= right) is !(right >= left), and for integers left > right
			case HlOp.JumpSignedLessOrEqual:
				if (float)
					instructions.emit(HlOp.JumpNotGreaterOrEqual, right, left, target);
				else
					instructions.emit(HlOp.JumpSignedGreater, left, right, target);
			case HlOp.JumpUnsignedLess:
				instructions.emit(HlOp.JumpUnsignedGreaterOrEqual, left, right, target);
			case HlOp.JumpUnsignedGreaterOrEqual:
				instructions.emit(HlOp.JumpUnsignedLess, left, right, target);
			case HlOp.JumpNull:
				instructions.emit(HlOp.JumpNotNull, left, target);
			case HlOp.JumpTrue:
				instructions.emit(HlOp.JumpFalse, left, target);
			case HlOp.JumpFalse:
				instructions.emit(HlOp.JumpTrue, left, target);
			case HlOp.JumpEqual:
				instructions.emit(HlOp.JumpNotEqual, left, right, target);
			default:
				throw new InternalError("Not a comparison jump");
		}

	static function isFloat(type:IrType):Bool
		return switch type {
			case F32 | F64: true;
			default: false;
		};

	static function emitFusedJump(instructions:HlBodyBuilder, op:HlOp, left:Int, right:Int, target:Int):Void
		switch op {
			case HlOp.JumpSignedLess, HlOp.JumpSignedLessOrEqual, HlOp.JumpUnsignedLess,
				HlOp.JumpUnsignedGreaterOrEqual, HlOp.JumpEqual:
				instructions.emit(op, left, right, target);
			case HlOp.JumpNull, HlOp.JumpTrue, HlOp.JumpFalse:
				instructions.emit(op, left, target);
			default:
				throw new InternalError("Not a comparison jump");
		}

	static function lowerComparison(lower:HlLower, output:IrValueId, left:IrValueId, right:IrValueId, operation:Int,
			leftNull:Bool,
			rightNull:Bool, registers:Array<Int>, registerTypes:Array<Int>, instructions:HlBodyBuilder):Void {
		var destination = HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
		var leftReg = HlSymbolLower.requireRegister(lower, left, registers),
			rightReg = HlSymbolLower.requireRegister(lower, right, registers);
		var trueLabel = HlSymbolLower.freshLabel(lower),
			endLabel = HlSymbolLower.freshLabel(lower);
		emitComparisonJump(instructions, operation, leftNull, rightNull, leftReg, rightReg, trueLabel);
		instructions.emit(HlOp.LoadBool, destination, 0);
		instructions.emit(HlOp.Jump, endLabel);
		instructions.emit(HlOp.Label, trueLabel);
		instructions.emit(HlOp.LoadBool, destination, 1);
		instructions.emit(HlOp.Label, endLabel);
	}
}
