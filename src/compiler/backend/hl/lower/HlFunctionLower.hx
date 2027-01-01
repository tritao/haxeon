package compiler.backend.hl.lower;

import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.lower.HlArrayLower;
import compiler.backend.hl.lower.HlLower;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;

/** Lowers one function's control-flow graph: its blocks, terminators, debug bindings and registers. */
@:allow(compiler.backend.hl.lower)
class HlFunctionLower {
	static function lowerFunction(lower:HlLower, source:IrBody, fnSymbol:SymbolId):HlFunction {
		lower.body = source;
		lower.loweringRow = -1;
		var body = source;
		lower.nextLabel = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= lower.nextLabel)
				lower.nextLabel = body.blockId(block) + 1;
		// The analyses read the body as it is, so they share its graph.
		var graph = lower.scratch.graph.reset(body),
			receiverClassId = compiler.ir.analysis.IrNonNullFacts.receiverClassId(body),
			receiver = !receiverClassId.isNone()
				&& compiler.ir.analysis.IrNonNullFacts.isMethodReceiver(body, lower.view.shapeById(receiverClassId)),
			nonNull = compiler.ir.analysis.IrNonNullFacts.analyzeBody(body, graph, lower.scratch.nonNull, receiver,
				lower.view.nonNullById, lower.view.nonNullArgumentsById(fnSymbol), lower.view.nonNullReturnById,
				lower.view.nonNullGlobalById,
				lower.isPackedValueField),
			exactTypes = lower.scratch.exactTypes.reset(body, graph);
		// Tables about values are indexed by value id, which is dense within a function: a register (-1 before its
		// definition), whether the value is a null constant, and how many operands read it.
		var valueLimit = body.valueLimit();
		var registers = compiler.ir.IrPassScratch.filledInts(lower.scratch.registers, valueLimit, -1);
		var registerTypes = lower.scratch.registerTypes;
		registerTypes.truncate(0);
		var nullValues = compiler.ir.IrPassScratch.filledBools(lower.scratch.nullValues, valueLimit, false);
		var hasPointerOffsets = false;
		lower.hasFoldedAddresses = false;
		var uses = compiler.ir.IrPassScratch.filledInts(lower.scratch.uses, valueLimit, 0);
		var catchValues = compiler.ir.IrPassScratch.filledInts(lower.scratch.catchValues, lower.nextLabel, -1);
		lower.viewedArrays.clear();
		lower.definedViews.clear();
		lower.hasViewedArrays = false;
		var accesses = lower.valueArrayAccesses;
		for (index in 0...body.argumentCount())
			HlSymbolLower.defineRegister(lower, body.argument(index), registers, registerTypes);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0) {
				for (operand in 0...body.operandCount(row))
					uses[body.operand(row, operand)]++;
				if (row != terminator) {
					var output = body.output(row);
					if (output.exists())
						HlSymbolLower.defineRegister(lower, output, registers, registerTypes);
					switch body.opcode(row) {
						case IrOpcode.ConstNull:
							nullValues[output] = true;
						case IrOpcode.PointerOffset:
							hasPointerOffsets = true;
						case IrOpcode.Catch:
							catchValues[body.blockId(block)] = output;
						case IrOpcode.Call if (accesses.isInline(body, row)):
							lower.viewedArrays.set(body.operand(row, 0), true);
							lower.hasViewedArrays = true;
						default:
					}
				}
				row = body.nextRow(row);
			}
		}
		var scalarOptionals = lower.scratch.scalarLocals;
		scalarOptionals.reset(body, lower.view, lower.allocateRegister);
		if (hasPointerOffsets)
			HlIntrinsicLower.foldPointerOffsets(lower, uses);
		// An array boxed only to be cast back to an array, as a coercion between array types does, is the same HashLink array
		// (`HlType.Array` carries no element type): the cast takes the array itself unchecked, and the box is not made.
		var arrayRecasts = compiler.ir.IrPassScratch.filledInts(lower.scratch.arrayRecasts, valueLimit, -1),
			unboxedArrays = lower.scratch.unboxedArrays;
		unboxedArrays.clear();
		if (body.mayContain(IrOpcode.ToDyn) && body.mayContain(IrOpcode.SafeCast))
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					if (HlLoweringDecisions.isArrayRecast(body, row, uses)) {
						arrayRecasts[body.output(body.nextRow(row))] = body.operand(row, 0);
						unboxedArrays.add(body.output(row));
					}
					row = body.nextRow(row);
				}
			}
		HlControlFlowLower.groupPhiMoves(lower);

		// Each value's debug bindings, in the order the body has them: the first, and from each the next for the same value.
		var bindingCount = body.bindingCount(),
			firstBinding = compiler.ir.IrPassScratch.filledInts(lower.scratch.firstBinding, valueLimit, -1),
			nextBinding = compiler.ir.IrPassScratch.filledInts(lower.scratch.nextBinding, bindingCount, -1),
			debugAssignments = lower.scratch.debugAssignments,
			assignmentBindings = lower.scratch.assignmentBindings;
		debugAssignments.truncate(0);
		assignmentBindings.truncate(0);
		var inlineVariables = lower.scratch.inlineVariables, inlinePositions = lower.scratch.inlinePositions;
		inlineVariables.truncate(0);
		inlinePositions.truncate(0);
		// A release build shares registers, and writes no frames for a debugger to show a variable in.
		var firstInline:Null<Array<Int>> = null;
		if (bindingCount > 0) {
			var index = bindingCount;
			while (index > 0) {
				index--;
				var value = body.bindingValue(index);
				if (!body.isInlineBinding(index)) {
					nextBinding[index] = firstBinding[value];
					firstBinding[value] = index;
				} else if (lower.developmentMetadata) {
					var heads = firstInline;
					if (heads == null)
						firstInline = heads = compiler.ir.IrPassScratch.filledInts(lower.scratch.firstInlineBinding,
							valueLimit, -1);
					nextBinding[index] = heads[value];
					heads[value] = index;
				}
			}
			for (argument in 0...body.argumentCount()) {
				var binding = firstBinding[body.argument(argument)];
				while (binding >= 0) {
					debugAssignments.push(HlSymbolLower.internString(lower, body.bindingName(binding)));
					debugAssignments.push(-1);
					debugAssignments.push(-1);
					assignmentBindings.push(binding);
					binding = nextBinding[binding];
				}
				if (firstInline != null)
					recordInline(lower, firstInline[body.argument(argument)], nextBinding,
						registers[body.argument(argument)], -1);
			}
		}
		lower.arrayBounds.startFunction(body, graph);
		lower.elementFailures.truncate(0);
		lower.hasTry = graph.hasTry;
		lower.exitOffsets.clear();
		var instructions = lower.scratch.hlBody, debugLocations = lower.scratch.debugLocations;
		instructions.reset();
		debugLocations.truncate(0);
		// A jump to the block written next is left out: control falls through to it.
		lower.fusedDynGetCasts.truncate(0);
		var emitted = HlControlFlowLower.layOut(lower), layoutPositions = lower.scratch.layoutPositions;
		for (layoutIndex in 0...emitted.length) {
			var block = emitted[layoutIndex],
				id = body.blockId(block),
				fallsThroughTo = layoutIndex + 1 < emitted.length ? body.blockId(emitted[layoutIndex + 1]) : -1,
				terminator = body.terminatorRow(block),
				last = body.lastRow(block);
			if (last == terminator)
				last = terminator >= 0 ? body.previousRow(terminator) : -1;
			instructions.emit(HlOp.Label, id);
			debugLocations.push(HlControlFlowLower.debugLocation(lower, HlControlFlowLower.blockPosition(body, block)));
			// Arguments and phis are defined when the block starts: their value array views are resolved here.
			if (lower.hasViewedArrays) {
				var viewStart = instructions.length;
				if (block == 0)
					for (argument in 0...body.argumentCount())
						HlArrayLower.defineValueArrayView(lower, body.argument(argument), instructions, registers,
							registerTypes);
				var row = body.firstRow(block);
				while (row >= 0 && row != terminator) {
					if (body.opcode(row) == IrOpcode.Phi)
						HlArrayLower.defineValueArrayView(lower, body.output(row), instructions, registers,
							registerTypes);
					row = body.nextRow(row);
				}
				HlControlFlowLower.appendDebugLocations(lower, debugLocations, instructions.length - viewStart,
					HlControlFlowLower.blockPosition(body, block));
			}
			// A comparison that ends its block and feeds only that block's branch becomes the branch itself, with
			// no Bool in between: the loop test then costs one compare-and-jump instead of a compare, two moves and a test.
			var fusedCondition = -1,
				fusedStringEqualRow = -1,
				fusedOp = -1,
				fusedA = 0,
				fusedB = 0,
				fusedFloat = false;
			if (terminator >= 0 && last >= 0 && body.opcode(terminator) == IrOpcode.Branch
				&& body.auxInt(terminator, 0) != body.auxInt(terminator, 1)) {
				var condition = body.operand(terminator, 0);
				if (uses[condition] == 1 && firstBinding[condition] < 0
					&& (body.output(last):Int) == (condition:Int))
					switch body.opcode(last) {
						case IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual,
							IrOpcode.Equal, IrOpcode.RefEqual, IrOpcode.ExactTypeTest:
							fusedCondition = condition;
						case IrOpcode.Call if (body.operandCount(last) == 2):
							var callKind = HlLoweringDecisions.classifyCall(body.symbol(last).name,
								body.symbol(last).intrinsic());
							if (callKind == StringEqual) {
								fusedCondition = condition;
								fusedStringEqualRow = last;
							}
						default:
					}
			}
			lower.arrayBounds.startBlock(id);
			// Clearing a map a loop once walked makes a record of it, even when the map is empty, as it is for nearly every block.
			if (!Maps.isEmpty(lower.elementOffsets))
				lower.elementOffsets.clear();
			// An offset depends on its index alone, so it holds in a block entered only from the one that computed it.
			var entered = graph.predecessorCount(id) == 1 ? lower.exitOffsets.get(graph.predecessor(id, 0)) : null;
			if (entered != null) {
				var at = 0;
				while (at < entered.length) {
					lower.elementOffsets.set(lower.arrayBounds.pair(IrValueId.of(entered[at]),
						IrValueId.of(entered[at + 1])),
						entered[at + 2]);
					at += 3;
				}
			}
			lower.valueArrayViews.clear();
			var row = body.firstRow(block);
			while (row >= 0 && row != terminator) {
				var instructionStart = instructions.length, opcode = body.opcode(row);
				lower.arrayBounds.step(row);
				var output = body.output(row), receiver = HlLoweringDecisions.receiverOf(body, row);
				if (receiver.exists() && scalarOptionals.get(receiver) == null && !nonNull.has(row))
					instructions.emit(HlOp.NullCheck, HlSymbolLower.requireRegister(lower, receiver, registers));
				lower.loweringRow = row;
				HlRowLower.lowerRow(lower, row, opcode, output, id, fusedCondition, registers, registerTypes,
					instructions, uses,
					nonNull, exactTypes, firstBinding, arrayRecasts, catchValues);
				if (fusedCondition >= 0 && (output:Int) == fusedCondition && lower.fusedPendingOp >= 0) {
					fusedOp = lower.fusedPendingOp;
					fusedA = lower.fusedPendingA;
					fusedB = lower.fusedPendingB;
					fusedFloat = lower.fusedPendingFloat;
					lower.fusedPendingOp = -1;
				}
				if (output.exists())
					HlArrayLower.defineValueArrayView(lower, output, instructions, registers, registerTypes);
				HlControlFlowLower.appendDebugLocations(lower, debugLocations, instructions.length - instructionStart,
					body.position(row));
				if (output.exists() && instructions.length > instructionStart) {
					assignBindings(lower, firstBinding[output], nextBinding, instructionStart);
					if (firstInline != null)
						recordInline(lower, firstInline[output], nextBinding, registers[output], instructionStart);
				}
				row = body.nextRow(row);
			}
			lower.arrayBounds.endBlock(id);
			// The handler of a try begun here may be entered before the offsets computed after that.
			if (!lower.arrayBounds.beganTry && !Maps.isEmpty(lower.elementOffsets)) {
				var offsets:Array<Int> = [];
				for (pair => register in lower.elementOffsets) {
					offsets.push(lower.arrayBounds.pairArray(pair));
					offsets.push(lower.arrayBounds.pairIndex(pair));
					offsets.push(register);
				}
				lower.exitOffsets.set(id, offsets);
			}
			if (terminator < 0)
				throw new InternalError('Reachable IR block $id has no terminator');
			var terminatorStart = instructions.length;
			switch body.opcode(terminator) {
				case IrOpcode.Unreachable:
					// The fatal runtime native aborts the process and is not an exception, so no Haxe code can catch it. The block still needs an
					// ending the bytecode accepts: a throw of null that is never reached.
					instructions.emit(HlOp.Call0, HlSymbolLower.temporaryRegister(lower, IrType.Void, registerTypes),
						HlCallLower.requireFunction(lower, "__unreachable"));
					var neverThrown = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes);
					instructions.emit(HlOp.LoadNull, neverThrown);
					instructions.emit(HlOp.Throw, neverThrown);
				case IrOpcode.Return:
					instructions.emit(HlOp.Return,
						HlSymbolLower.requireRegister(lower, body.operand(terminator, 0), registers));
				case IrOpcode.Throw:
					instructions.emit(HlOp.Throw,
						HlSymbolLower.requireRegister(lower, body.operand(terminator, 0), registers));
				case IrOpcode.Rethrow:
					instructions.emit(HlOp.Rethrow,
						HlSymbolLower.requireRegister(lower, body.operand(terminator, 0), registers));
				case IrOpcode.Jump:
					var target = body.aux(terminator);
					if (HlControlFlowLower.hasPhiMoves(lower, id, target)) {
						HlControlFlowLower.emitPhiMoves(lower, id, registers, registerTypes, instructions);
						for (write in 0...lower.scratch.writtenValues.length) {
							var written = lower.scratch.writtenValues[write],
								at = lower.scratch.writtenPositions[write];
							assignBindings(lower, firstBinding[written], nextBinding, at);
							if (firstInline != null)
								recordInline(lower, firstInline[written], nextBinding, registers[written], at);
						}
					}
					if (target != fallsThroughTo)
						instructions.emit(HlOp.Jump, target);
				case IrOpcode.Branch:
					var condition = body.operand(terminator, 0),
						yes = body.auxInt(terminator, 0),
						no = body.auxInt(terminator, 1);
					if (HlControlFlowLower.hasPhiMoves(lower, id, yes) || HlControlFlowLower.hasPhiMoves(lower, id, no))
						throw new InternalError("Phi elimination requires split critical edges");
					if (yes == no) {
						if (yes != fallsThroughTo)
							instructions.emit(HlOp.Jump, yes);
					} else if (fusedStringEqualRow >= 0) {
						HlIntrinsicLower.lowerStringEqualBranch(lower, fusedStringEqualRow, yes, no, fallsThroughTo,
							registers, registerTypes,
							instructions, nonNull);
					} else if (yes == fallsThroughTo && no != fallsThroughTo) {
						// The taken side is written next: jump to the other side on the complement, and fall through.
						if (fusedOp >= 0)
							HlControlFlowLower.emitComplementJump(instructions, cast fusedOp, fusedA, fusedB, no,
								fusedFloat);
						else
							instructions.emit(HlOp.JumpFalse,
								HlSymbolLower.requireRegister(lower, condition, registers), no);
					} else {
						if (fusedOp >= 0)
							HlControlFlowLower.emitFusedJump(instructions, cast fusedOp, fusedA, fusedB, yes);
						else
							instructions.emit(HlOp.JumpTrue, HlSymbolLower.requireRegister(lower, condition, registers),
								yes);
						if (no != fallsThroughTo)
							instructions.emit(HlOp.Jump, no);
					}
				case IrOpcode.Switch:
					var count = body.successorCount(terminator), otherwise = body.auxInt(terminator, 0);
					for (index in 0...count)
						if (HlControlFlowLower.hasPhiMoves(lower, id, body.successor(terminator, index)))
							throw new InternalError("Phi elimination requires split critical edges");
					// HashLink's jump table takes only forward offsets: a target laid out before this block is reached through a
					// jump placed after the table. Values outside it fall through to the jump to `otherwise`.
					var stubLabels = lower.scratch.stubLabels,
						stubTargets = lower.scratch.stubTargets,
						entries = lower.scratch.switchEntries;
					stubLabels.truncate(0);
					stubTargets.truncate(0);
					entries.truncate(0);
					for (index in 0...count - 1) {
						var target = body.auxInt(terminator, 2 + index);
						if (layoutPositions[target] > layoutIndex)
							entries.push(target);
						else {
							var stub = -1;
							for (existing in 0...stubTargets.length)
								if (stubTargets[existing] == target)
									stub = stubLabels[existing];
							if (stub < 0) {
								stub = HlSymbolLower.freshLabel(lower);
								stubLabels.push(stub);
								stubTargets.push(target);
							}
							entries.push(stub);
						}
					}
					instructions.emitPool(HlOp.Switch,
						HlSymbolLower.requireRegister(lower, body.operand(terminator, 0), registers), 0,
						entries);
					if (otherwise != fallsThroughTo || stubLabels.length > 0)
						instructions.emit(HlOp.Jump, otherwise);
					for (stub in 0...stubLabels.length) {
						instructions.emit(HlOp.Label, stubLabels[stub]);
						instructions.emit(HlOp.Jump, stubTargets[stub]);
					}
				default:
					throw new InternalError('IR body row $terminator is not a terminator');
			}
			HlControlFlowLower.appendDebugLocations(lower, debugLocations, instructions.length - terminatorStart,
				body.position(terminator));
		}
		HlArrayLower.emitElementFailures(lower, instructions, debugLocations, registers, registerTypes);

		var scopedAssignments:Null<Array<Int>> = null;
		if (debugAssignments.length > 0) {
			var assignments:Array<Int> = [],
				scopeEnds = compiler.ir.IrPassScratch.filledInts(lower.scratch.scopeEnds, body.bindingCount(), -2);
			assignments.resize(debugAssignments.length);
			HlControlFlowLower.collectLocatedRuns(lower, debugLocations);
			var at = 0;
			for (index in 0...assignmentBindings.length) {
				var position = debugAssignments[at + 1];
				assignments[at] = debugAssignments[at];
				assignments[at + 1] = position;
				assignments[at + 2] = position < 0
					? -1 : HlControlFlowLower.scopeEndPosition(lower, assignmentBindings[index], position,
					instructions.length, scopeEnds);
				at += 3;
			}
			scopedAssignments = assignments;
		}
		var name = body.name, argumentCount = body.argumentCount(), result = IrTypeIds.type(body.result);
		var key = lower.view.typedInterfaceKeyById(fnSymbol);
		if (key != null) {
			var handleType = IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.SLOT_TYPE)),
				handle = HlSymbolLower.temporaryRegister(lower, handleType, registerTypes),
				keyRegister = HlSymbolLower.temporaryRegister(lower, IrType.TypeRef, registerTypes),
				receiver = HlSymbolLower.temporaryRegister(lower, IrType.Dyn, registerTypes),
				entry = HlSymbolLower.temporaryRegister(lower,
					IrType.Abstract(SymbolTable.intern(HlTypedMethodTables.ENTRY_TYPE)),
					registerTypes),
				callable = HlSymbolLower.temporaryRegister(lower, IrType.Function([IrType.Dyn]
					.concat([for (i in 1...argumentCount) body.valueType(body.argument(i))]), result),
					registerTypes),
				resultRegister = HlSymbolLower.temporaryRegister(lower, result, registerTypes),
				global = HlSymbolLower.internGlobalSlot(lower, "$typed-method-slot:" + key, handleType),
				fallback = HlSymbolLower.freshLabel(lower),
				initialize = HlSymbolLower.freshLabel(lower),
				ready = HlSymbolLower.freshLabel(lower);
			var fast = lower.scratch.resetFastBody();
			fast.emit(HlOp.GlobalGet, handle, global);
			fast.emit(HlOp.JumpNull, handle, initialize);
			fast.emit(HlOp.Jump, ready);
			fast.emit(HlOp.Label, initialize);
			fast.emit(HlOp.LoadType, keyRegister,
				HlSymbolLower.internType(lower, IrType.Abstract(SymbolTable.intern(key))));
			fast.emit(HlOp.Call1, handle, HlCallLower.requireFunction(lower, HlTypedMethodTables.SLOT_NATIVE),
				keyRegister);
			fast.emit(HlOp.GlobalSet, global, handle);
			fast.emit(HlOp.Label, ready);
			HlIntrinsicLower.emitToDyn(lower, fast, receiver, 0, body.valueType(body.argument(0)), registerTypes);
			fast.emit(HlOp.Call2, entry, HlCallLower.requireFunction(lower, HlTypedMethodTables.ENTRY_NATIVE), receiver,
				handle);
			fast.emit(HlOp.JumpNull, entry, fallback);
			fast.emit(HlOp.UnsafeCast, callable, entry);
			fast.emitPool(HlOp.CallClosure, resultRegister, callable,
				[receiver].concat([for (i in 1...argumentCount) i]));
			fast.emit(HlOp.Return, resultRegister);
			fast.emit(HlOp.Label, fallback);
			var fastLen = fast.length;
			var first = debugLocations.length == 0
				? HlControlFlowLower.debugLocation(lower, IrPosition.generated("typed interface method table"))
				: debugLocations[0].withoutInlining();
			debugLocations = [for (_ in 0...fastLen) first].concat(debugLocations);
			instructions.prepend(fast);
			if (scopedAssignments != null) {
				var at = 0;
				while (at < scopedAssignments.length) {
					if (scopedAssignments[at + 1] >= 0)
						scopedAssignments[at + 1] += fastLen;
					if (scopedAssignments[at + 2] >= 0)
						scopedAssignments[at + 2] += fastLen;
					at += 3;
				}
			}
			var at = 1;
			while (at < inlinePositions.length) {
				if (inlinePositions[at] >= 0)
					inlinePositions[at] += fastLen;
				at += 3;
			}
		}
		HlControlFlowLower.dropUnreferencedLabels(lower, instructions, debugLocations, scopedAssignments,
			inlinePositions);
		if (inlinePositions.length > 0)
			scopedAssignments = trackInlineVariables(lower, scopedAssignments);
		// Release code shares registers between values that are not live at once; development code keeps one per value, which is
		// what a debugger shows a variable from.
		var allocated = lower.developmentMetadata ? registerTypes : lower.scratch.registerAllocation.run(instructions,
			registerTypes, argumentCount);
		if (!lower.developmentMetadata) {
			var i32Type = HlSymbolLower.internType(lower, IrType.I32),
				i64Type = HlSymbolLower.internType(lower, IrType.I64);
			lower.scratch.registerAllocation.foldIncrements(instructions, allocated, argumentCount, i32Type, i64Type,
				HlSymbolLower.internInt(lower, 1));
			allocated = lower.scratch.registerAllocation.cleanup(instructions, allocated, argumentCount, debugLocations,
				scopedAssignments, i32Type, i64Type);
		}
		var argTypes = argumentCount == 0
			? HlLower.EMPTY_IR_TYPES : [for (i in 0...argumentCount) body.valueType(body.argument(i))],
			lowered = HlFunction.ofBody(HlSymbolLower.internFunctionType(lower, argTypes, result),
				HlCallLower.requireFunction(lower, name),
				allocated == lower.scratch.registerTypes ? allocated.copy() : allocated, instructions.finish(),
				debugLocations.length == 0 ? null : debugLocations.copy(), null, scopedAssignments,
				packedInlineVariables(lower));
		lower.scratch.release();
		return lowered;
	}

	/**
	 * Records, at `position`, that `register` holds the inlined functions' variables of the bindings from `binding` on. A value
	 * no register holds, which a pass removed, shows nowhere.
	 */
	static function recordInline(lower:HlLower, binding:Int, nextBinding:Array<Int>, register:Int, position:Int):Void {
		var body = lower.requireBody();
		while (binding >= 0 && register >= 0) {
			lower.scratch.inlineVariables.push(HlControlFlowLower.debugLocation(lower,
				body.inlineBindingMarker(binding)).toInt());
			lower.scratch.inlineVariables.push(compiler.ir.IrSymbol.of(body.bindingName(binding)).id);
			lower.scratch.inlineVariables.push(register);
			lower.scratch.inlinePositions.push(0);
			lower.scratch.inlinePositions.push(position);
			lower.scratch.inlinePositions.push(-1);
			binding = nextBinding[binding];
		}
	}

	/**
	 * The VM keeps where a register's value is only for the instructions a debug assignment names: an instruction that sets an
	 * inlined function's variable, and none of the function's own, gets an assignment of `HlFunction.INLINE_ASSIGNMENT`, which
	 * no debugger shows. Assignments stay in position order.
	 */
	static function trackInlineVariables(lower:HlLower, assignments:Null<Array<Int>>):Null<Array<Int>> {
		var positions = lower.scratch.inlineTrackPositions, variables = lower.scratch.inlinePositions.length;
		positions.truncate(0);
		var at = 1;
		while (at < variables) {
			var position = lower.scratch.inlinePositions[at];
			if (position >= 0)
				positions.push(position);
			at += 3;
		}
		if (positions.length == 0)
			return assignments;
		std.Comparison.sort(positions);
		var name = HlSymbolLower.internString(lower, HlFunction.INLINE_ASSIGNMENT),
			result:Array<Int> = [],
			own:Null<Array<Int>> = assignments,
			ownLen = own == null ? 0 : own.length,
			next = 0,
			last = -1;
		for (position in positions) {
			if (position == last)
				continue;
			last = position;
			// arguments and captures come first, at negative positions
			if (own != null) {
				while (next < ownLen && own[next + 1] < position) {
					result.push(own[next]);
					result.push(own[next + 1]);
					result.push(own[next + 2]);
					next += 3;
				}
				if (next < ownLen && own[next + 1] == position)
					continue;
			}
			result.push(name);
			result.push(position);
			result.push(-1);
		}
		if (own != null)
			while (next < ownLen)
				result.push(own[next++]);
		return result;
	}

	/** The inline variables of the function lowered, as `HlFunction.inlineVariables` holds them. */
	static function packedInlineVariables(lower:HlLower):Null<Array<Int>> {
		var variables = lower.scratch.inlineVariables;
		if (variables.length == 0)
			return null;
		var result:Array<Int> = [];
		for (index in 0...Math.trunc(variables.length / 3)) {
			result.push(variables[index * 3]);
			result.push(variables[index * 3 + 1]);
			result.push(variables[index * 3 + 2]);
			result.push(lower.scratch.inlinePositions[index * 3 + 1]);
		}
		return result;
	}

	/**
	 * Records, at `position`, an assignment of every binding from `binding` on (through `nextBinding`) that has none there yet.
	 * Assignments are recorded in position order, so those at `position` are the last ones.
	 */
	static function assignBindings(lower:HlLower, binding:Int, nextBinding:Array<Int>, position:Int):Void {
		var body = lower.requireBody();
		var debugAssignments = lower.scratch.debugAssignments, assignmentBindings = lower.scratch.assignmentBindings;
		while (binding >= 0) {
			var identity = body.bindingIdentity(binding), seen = false, index = assignmentBindings.length;
			while (index > 0 && debugAssignments[(index - 1) * 3 + 1] == position) {
				index--;
				if (body.bindingIdentity(assignmentBindings[index]) == identity) {
					seen = true;
					break;
				}
			}
			if (!seen) {
				debugAssignments.push(HlSymbolLower.internString(lower, body.bindingName(binding)));
				debugAssignments.push(position);
				debugAssignments.push(-1);
				assignmentBindings.push(binding);
			}
			binding = nextBinding[binding];
		}
	}
}
