package compiler.backend.wasm;

import compiler.ir.cfg.IrBodyGraph;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrBody;
import compiler.core.InternalError;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.ir.model.Ir.IrCNative;
import compiler.ir.model.IrFunction;
import compiler.ir.cfg.IrSwitch;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.WasmCfgAnalysis;
import compiler.backend.wasm.gc.WasmGcMaps;
import compiler.backend.wasm.gc.WasmGcRoots.WasmSafepoint;
import compiler.backend.wasm.WasmLayout.WasmFieldLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.WasmFunctionLowerContext.WasmFunctionGcRootState;
import compiler.backend.wasm.WasmFunctionLowerContext.WasmFunctionExceptionState;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.linear.WasmLinearArrays;
import compiler.backend.wasm.linear.WasmLinearRuntime;

/** One open Wasm structured-control instruction, innermost last. */
private enum StructureFrame {
	/** A `loop` whose header is the given block; a back edge to it is a `br` to this frame. */
	LoopFrame(header:Int);

	/** A `block` that ends where the given merge node's code begins. */
	BlockFrame(followedBy:Int);

	/** An `if`/`else`. */
	IfFrame;

	/** A `block` that a `br_table` leaves to reach one switch arm, whose code follows its `end`; no edge targets it by name. */
	SwitchArmFrame;

	/** Neutral profile: the `block` around the function body that an uncaught exception leaves for the pending return. */
	PendingExceptionFrame;
}

/** Pending structured-control emission, held explicitly for arbitrarily deep CFGs. */
private enum StructureWork {
	Tree(id:Int);
	Within(id:Int, children:Array<Int>, count:Int);
	Edge(source:Int, target:Int);

	Close;
	Otherwise;
}

/** Everything one structured emission shares while it walks a function's dominator tree. */
private class StructuredEmission {
	public final structurer:WasmStructurer;
	public final functions:Map<String, Int>;
	public final values:Map<Int, Int>;
	public final layout:WasmLayout;
	public final allocator:Int;
	public final globals:Map<String, Int>;
	public final strings:Map<String, Int>;
	public final methods:Map<String, String>;
	public final closureTypes:Map<String, WasmClosureTypes>;
	public final frames:Array<StructureFrame> = [];
	public final phiBlocks:Map<Int, Bool> = [];

	/**
	 * With Wasm exceptions, the caught value's type: a handler's `block` then yields it, so a `catch` or a throw enters the
	 * handler by branching with the value, and the rewrite to `try_table` catches straight to that block.
	 */
	public var handlerPayload:Null<WasmValueType> = null;

	public function new(structurer:WasmStructurer,
			functions:Map<String, Int>,
			values:Map<Int, Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>) {
		this.structurer = structurer;
		this.functions = functions;
		this.values = values;
		this.layout = layout;
		this.allocator = allocator;
		this.globals = globals;
		this.strings = strings;
		this.methods = methods;
		this.closureTypes = closureTypes;
	}

	/** The branch depth, counted from the innermost open frame, of the nearest frame matching `matches`. */
	public function depthOf(matches:StructureFrame->Bool):Int {
		var depth = 0, index = frames.length - 1;
		while (index >= 0) {
			if (matches(frames[index])) return depth;
			depth++;
			index--;
		}
		throw new InternalError('No enclosing frame for a branch in ${structurer.functionName}');
	}

	/** The branch depth to where an exception raised here goes: the `block` handler `handler` follows, or, with -1, the pending return. */
	public function exceptionDepth(handler:Int):Int
		return depthOf(frame -> switch frame {
			case BlockFrame(followedBy): followedBy == handler;
			case PendingExceptionFrame: handler < 0;
			default: false;
		});
}

class WasmFunctionLower {
	final context:WasmFunctionLowerContext;

	/** The function's body, which lowering reads row by row. */
	final ir:IrBody;

	/** The rows whose receiver is proven non-null (`IrNonNullFacts.analyzeBody`). */
	final nonNull:compiler.ir.model.IrPassScratch.IrValueMarks;

	/** The class or record an object type names, for `dereferencedValue`. */
	final objectNamed:String->Null<compiler.ir.model.Ir.IrObject>;
	final nullValues:Map<Int, Bool> = [];

	function new(context:WasmFunctionLowerContext) {
		this.context = context;
		ir = context.body;
		var resolution = compiler.ir.analysis.IrMethodResolution.ofProgram(context.program),
			receiverClass = compiler.ir.analysis.IrNonNullFacts.receiverClass(ir);
		objectNamed = resolution.object;
		nonNull = compiler.ir.analysis.IrNonNullFacts.analyzeBody(ir, new IrBodyGraph().reset(ir),
			new compiler.ir.model.IrPassScratch.IrNonNullScratch(),
			receiverClass != null
			&& compiler.ir.analysis.IrNonNullFacts.isMethodReceiver(ir, objectNamed(receiverClass)),
			compiler.ir.analysis.IrNonNullFields.of(context.program).fieldsOf);
		for (block in 0...ir.blockCount()) {
			var row = ir.firstRow(block);
			while (row >= 0) {
				if (ir.opcode(row) == IrOpcode.ConstNull)
					nullValues.set(ir.output(row), true);
				row = ir.nextRow(row);
			}
		}
	}

	static function requiredLocal(locals:Map<Int, Int>, valueId:Int):Int {
		if (!locals.exists(valueId)) throw new InternalError('Unknown Wasm local for value $valueId');
		return locals.get(valueId);
	}

	static function requiredBlockIndex(blocks:Map<Int, Int>, blockId:Int):Int {
		if (!blocks.exists(blockId)) throw new InternalError('Unknown Wasm block $blockId');
		return blocks.get(blockId);
	}

	public static function lower(module:WasmModule,
			fn:IrFunction,
			functions:Map<String, Int>,
			type:WasmFunctionType,
			layout:WasmLayout,
			allocator:Int,
			rootTop:Int,
			rootFrameTop:Int,
			rootLimit:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>,
			tableSlots:Map<String, Int>,
			exceptionTag:Null<Int>,
			rootPoints:Array<WasmSafepoint>,
			program:IrProgram,
			representation:WasmRepresentationSet,
			staticDataAddresses:Map<String, Int>,
			?runtimeNeutral:Bool = false,
			?hasHaxeExceptions:Bool = false,
			?pendingExceptionFlag:Null<Int>,
			?pendingExceptionValue:Null<Int>):WasmFunction {
		var context = new WasmFunctionLowerContext(module,
			fn,
			program,
			representation,
			tableSlots,
			staticDataAddresses,
			exceptionTag,
			rootPoints,
			runtimeNeutral,
			hasHaxeExceptions,
			pendingExceptionFlag,
			pendingExceptionValue);
		return new WasmFunctionLower(context).lowerFunction(functions,
			type,
			layout,
			allocator,
			rootTop,
			rootFrameTop,
			rootLimit,
			globals,
			strings,
			methods,
			closureTypes);
	}

	function lowerFunction(functions:Map<String, Int>,
			type:WasmFunctionType,
			layout:WasmLayout,
			allocator:Int,
			rootTop:Int,
			rootFrameTop:Int,
			rootLimit:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>):WasmFunction {
		var fn = context.irFunction,
			analysis = new WasmCfgAnalysis(ir),
			placement = context.placement,
			valueLocals = context.valueLocals,
			locals = context.locals;
		var rootLocals:Array<Int> = [],
			rootIds:Map<Int, Bool> = [],
			live:Map<Int, Map<Int, Array<Int>>> = [],
			scalarRoots:Map<Int, Array<Int>> = [],
			synthetic = -1;
		for (owner => locals in context.representation.model.scalarReferenceLocals()) {
			var ids:Array<Int> = [];
			for (local in locals) {
				var id = synthetic--;
				valueLocals.set(id, local);
				ids.push(id);
			}
			scalarRoots.set(owner, ids);
		}
		for (point in context.rootPoints) {
			var blockLive = live.get(point.block);
			if (blockLive == null) {
				blockLive = [];
				live.set(point.block, blockLive);
			}
			var references:Array<Int> = [];
			for (valueId in point.liveReferences) if (scalarRoots.exists(valueId)) for (id in scalarRoots.get(valueId))
				references.push(id);
			else references.push(valueId);
			blockLive.set(point.instruction, references);
			for (valueId in references) {
				rootIds.set(valueId, true);
			}
		}
		var rootValueIds = [for (valueId in rootIds.keys()) valueId];
		rootValueIds.sort((left, right) -> left - right);
		var slotByValue:Map<Int, Int> = [];
		for (index in 0...rootValueIds.length) {
			slotByValue.set(rootValueIds[index], index);
			rootLocals.push(requiredLocal(valueLocals, rootValueIds[index]));
		}
		var rootFrame = rootLocals.length == 0 ? null : placement.allocate(I32);
		context.gcRootState = rootFrame == null ? null : {
			frame: rootFrame,
			top: rootTop,
			frameTop: rootFrameTop,
			slots: rootLocals,
			slotByValue: slotByValue,
			live: live,
			size: align(12 + rootLocals.length * 4, 8)
		};
		// Structured code reaches a handler with a branch, as the graph knows which handler each row throws to; the
		// dispatcher keeps the active handler in a local, and is left only for irreducible control flow and handlers the
		// graph cannot place.
		var structurer = new WasmStructurer(analysis),
			structured = structurer.canUseStructured() && analysis.graph.staticHandlers;
		// In the neutral profile every function in an exception-enabled module handles exceptions: a callee can return a
		// pending exception to a caller that owns the active Haxe handler.
		context.exceptionState = null;
		var saved:Map<Int, Int> = [], tries = false;
		if (context.exceptionTag != null || (context.runtimeNeutral && context.hasHaxeExceptions))
			for (block in 0...ir.blockCount()) {
				var row = ir.firstRow(block);
				while (row >= 0) {
					if (ir.opcode(row) == IrOpcode.BeginTry) {
						tries = true;
						if (!structured && !saved.exists(ir.auxInt(row, 0)))
							saved.set(ir.auxInt(row, 0), placement.allocate(I32));
					}
					row = ir.nextRow(row);
				}
			}
		if ((context.exceptionTag != null && tries) || (context.runtimeNeutral && context.hasHaxeExceptions)) {
			var blocks:Map<Int, Int> = [], orderIndex = 0;
			for (id in analysis.graph.order) blocks.set(id, orderIndex++);
			context.exceptionState = {
				handler: structured ? -1 : placement.allocate(I32),
				exception: placement.allocate(context.representation.values.valueType(Dyn)),
				saved: saved,
				blocks: blocks,
				tag: context.exceptionTag
			};
		}
		var body:Array<WasmInstruction>;
		if (structured) body = lowerStructured(structurer,
			functions,
			valueLocals,
			layout,
			allocator,
			globals,
			strings,
			methods,
			closureTypes);
		else {
			var pc = placement.allocate(I32);
			body = lowerDispatcher(analysis,
				functions,
				valueLocals,
				pc,
				layout,
				allocator,
				globals,
				strings,
				methods,
				closureTypes);
		}
		var rootState = context.gcRootState;
		if (rootState != null) {
			var rooted:Array<WasmInstruction> = rootPrologue(rootState, rootLimit);
			rooted = rooted.concat(body);
			if (context.exceptionTag != null && !context.runtimeNeutral) {
				var exceptionLocal = placement.allocate(context.representation.values.valueType(Dyn)),
					protectedBody:Array<WasmInstruction> = [Try(null)];
				protectedBody = protectedBody.concat(rooted);
				protectedBody = protectedBody.concat([Catch(context.exceptionTag), LocalSet(exceptionLocal)]);
				restoreRoots(protectedBody);
				protectedBody = protectedBody.concat([
					LocalGet(exceptionLocal),
					Throw(context.exceptionTag),
					End,
					Unreachable
				]);
				rooted = protectedBody;
			}
			body = rooted;
		}
		var cleanup:Array<WasmInstruction> = [];
		restoreRoots(cleanup);
		var wrapped = context.representation.model.scalarExceptionWrapper(ir, body, valueLocals, context.exceptionTag,
			cleanup);
		if (wrapped != null) body = wrapped;
		body = WasmOptimizer.optimize(body);
		var compacted = WasmOptimizer.compactLocals(body, locals, type.parameters.length, context.module.functionType);
		body = compacted.body;
		locals = compacted.locals;
		return new WasmFunction(fn.name, type, locals, body);
	}

	function lowerStructured(structurer:WasmStructurer,
			functions:Map<String, Int>,
			values:Map<Int, Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [],
			state = new StructuredEmission(structurer,
				functions,
				values,
				layout,
				allocator,
				globals,
				strings,
				methods,
				closureTypes);
		// Only edges into a block with phis copy anything.
		for (block in 0...ir.blockCount()) {
			var row = ir.firstRow(block);
			while (row >= 0) {
				if (ir.opcode(row) == IrOpcode.Phi && !ir.valueType(ir.output(row)).match(Void))
					state.phiBlocks.set(ir.blockId(block), true);
				row = ir.nextRow(row);
			}
		}
		var graph = structurer.analysis.graph;
		for (id in graph.order)
			if (graph.isHandler(id) && state.phiBlocks.exists(id))
				throw new InternalError('The handler $id in ${ir.name} has phis, which no edge into it assigns');
		// Neutral profile: an exception no handler here catches leaves this block for the pending return after it.
		var pending = context.runtimeNeutral && context.exceptionState != null;
		if (context.exceptionState != null && !pending)
			state.handlerPayload = context.representation.values.valueType(Dyn);
		if (pending) {
			body.push(Block(null));
			state.frames.push(PendingExceptionFrame);
		}
		structuredTree(body, state, ir.blockId(0));
		body.push(Unreachable);
		if (pending) {
			body.push(End);
			emitPendingReturn(body, context.exceptionState);
		}
		return body;
	}

	/** Emit the dominator tree without consuming the compiler host's call stack. */
	function structuredTree(body:Array<WasmInstruction>, state:StructuredEmission, id:Int):Void {
		var pending:Array<StructureWork> = [Tree(id)];
		while (true) switch pending.pop() {
			case null:
				break;
			case Tree(blockId):
				if (state.structurer.isLoopHeader(blockId)) {
					body.push(Loop(null));
					state.frames.push(LoopFrame(blockId));
					pending.push(Close);
				}
				var children = state.structurer.mergeChildrenOf(blockId);
				pending.push(Within(blockId, children, children.length));
			case Within(blockId, children, count):
				if (count > 0) {
					var last = children[count - 1];
					body.push(Block(state.structurer.analysis.graph.isHandler(last) ? state.handlerPayload : null));
					state.frames.push(BlockFrame(last));
					pending.push(Tree(last));
					pending.push(Close);
					pending.push(Within(blockId, children, count - 1));
				} else {
					var block = state.structurer.analysis.graph.indexOf(blockId),
						handler = emitBlockInstructions(body, block, state);
					var row = ir.terminatorRow(block);
					if (row < 0) throw new InternalError('Reachable block $blockId has no terminator');
					switch ir.opcode(row) {
						case IrOpcode.Unreachable:
							body.push(Unreachable);
						case IrOpcode.Return:
							var value = ir.value(ir.operand(row, 0));
							restoreRoots(body);
							if ((switch (value.type) {
								case Void:
									false;
								default:
									true;
							})) body.push(LocalGet(requiredLocal(state.values, value.id)));
							body.push(Return);
						case IrOpcode.Throw, IrOpcode.Rethrow:
							var value = requiredLocal(state.values, ir.operand(row, 0));
							var exceptions = context.exceptionState;
							if (handler >= 0 && !context.runtimeNeutral && exceptions != null) emit(body, [
								LocalGet(value),
								Br(state.exceptionDepth(handler))
							]);
							else emitThrow(body, value);
						case IrOpcode.Jump:
							pending.push(Edge(blockId, ir.aux(row)));
						case IrOpcode.Switch:
							var value = ir.value(ir.operand(row, 0)),
								otherwise = ir.auxInt(row, 0),
								targets = [for (index in 2...ir.runLength(row)) ir.auxInt(row, index)];
							// One `block` per distinct successor, innermost first in the arm order, and one `br_table` inside
							// the innermost: leaving block k reaches arm k's code, which follows that block's `end`. Every arm
							// ends in a branch or an exit, so none runs into the next.
							var arms = IrSwitch.successors(targets, otherwise);
							if (arms.length == 1)
								pending.push(Edge(blockId, arms[0]));
							else {
								for (_ in 0...arms.length) {
									body.push(Block(null));
									state.frames.push(SwitchArmFrame);
								}
								body.push(LocalGet(requiredLocal(state.values, value.id)));
								body.push(BrTable([for (target in targets) arms.indexOf(target)],
									arms.indexOf(otherwise)));
								var arm = arms.length;
								while (arm-- > 0) {
									pending.push(Edge(blockId, arms[arm]));
									pending.push(Close);
								}
							}
						case IrOpcode.Branch:
							var condition = ir.value(ir.operand(row, 0)),
								yes = ir.auxInt(row, 0),
								no = ir.auxInt(row, 1);
							if (yes == no) pending.push(Edge(blockId, yes));
							else {
								emit(body, [LocalGet(requiredLocal(state.values, condition.id)), If(null)]);
								state.frames.push(IfFrame);
								pending.push(Close);
								pending.push(Edge(blockId, no));
								pending.push(Otherwise);
								pending.push(Edge(blockId, yes));
							}
						default:
							throw new InternalError('Block $blockId ends in a row that is not a terminator');
					}
				}
			case Edge(source, target):
				if (state.phiBlocks.exists(target)) emitEdgeCopies(body, source,
					state.structurer.analysis.graph.indexOf(target), state.values);
				if (state.structurer.isBackEdge(source, target)) body.push(Br(state.depthOf(frame -> switch frame {
					case LoopFrame(header):
						header == target;
					default:
						false;
				})));
				else if (state.structurer.isMergeNode(target)) body.push(Br(state.depthOf(frame -> switch frame {
					case BlockFrame(followedBy):
						followedBy == target;
					default:
						false;
				})));
				else pending.push(Tree(target));
			case Close:
				switch state.frames.pop() {
					case BlockFrame(followedBy) if (state.handlerPayload != null
						&& state.structurer.analysis.graph.isHandler(followedBy)):
						// Only branches carrying the caught value reach the handler; the code before `end` never falls into it.
						var exceptions = context.exceptionState;
						if (exceptions == null)
							throw new InternalError('A handler in ${ir.name} has no exception state');
						emit(body, [Unreachable, End, LocalSet(exceptions.exception)]);
					default:
						body.push(End);
				}
			case Otherwise:
				body.push(Else);
		}
	}

	/**
	 * Emits block `block`'s rows but its terminator and returns the handler active at the terminator, or -1. With Wasm
	 * exceptions, the rows a handler covers run in a `try` that branches to it; in the neutral profile a raised exception
	 * branches to the handler, or to the pending return, from where it is raised (`context.exceptionDepth`).
	 */
	function emitBlockInstructions(body:Array<WasmInstruction>, block:Int, state:StructuredEmission):Int {
		var id = ir.blockId(block),
			exceptions = context.exceptionState,
			handler = exceptions == null ? -1 : state.structurer.analysis.graph.handlerAtEntry(id),
			neutral = context.runtimeNeutral && exceptions != null,
			covered:Array<WasmInstruction> = [];
		function flush():Void {
			var tag = exceptions == null || neutral ? null : exceptions.tag;
			if (handler >= 0 && exceptions != null && tag != null && raises(covered)) {
				body.push(Try(null));
				emit(body, covered);
				emit(body, [
					Catch(tag),
					Br(state.exceptionDepth(handler) + 1),
					End
				]);
			} else
				emit(body, covered);
			covered = [];
		}
		if (neutral)
			context.exceptionDepth = state.exceptionDepth(handler);
		// Its phis were assigned on the edge that entered it (emitEdgeCopies).
		var terminator = ir.terminatorRow(block), row = ir.firstRow(block), index = 0;
		while (row >= 0 && row != terminator) {
			// Safepoint liveness describes the instruction's entry state; snapshot before it can allocate or collect.
			snapshotRoots(covered, id, index);
			switch ir.opcode(row) {
				case IrOpcode.Phi:
				case IrOpcode.BeginTry, IrOpcode.EndTry:
					flush();
					handler = ir.opcode(row) == IrOpcode.BeginTry ? ir.auxInt(row,
						0) : state.structurer.analysis.graph.outerHandler(ir.auxInt(row, 0));
					if (neutral)
						context.exceptionDepth = state.exceptionDepth(handler);
				case opcode:
					// The neutral profile carries an exception in the pending globals until its handler takes it.
					if (opcode == IrOpcode.Catch && neutral && exceptions != null)
						emit(covered, [
							GlobalGet(requiredPendingExceptionValue()),
							LocalSet(exceptions.exception),
							I32Const(0),
							GlobalSet(requiredPendingExceptionFlag()),
							I32Const(0),
							GlobalSet(requiredPendingExceptionValue())
						]);
					var start = covered.length;
					lowerInstruction(covered, row, state.values, state.functions, state.layout, state.allocator,
						state.globals, state.strings, state.methods, state.closureTypes, nonNull.has(row));
					if (neutral && containsCall(covered.slice(start)))
						emitPendingCallBranch(covered);
			}
			row = ir.nextRow(row);
			index++;
		}
		flush();
		return handler;
	}

	/** Whether `instructions` can raise a Wasm exception: a throw, or a call. */
	static function raises(instructions:Array<WasmInstruction>):Bool {
		for (instruction in instructions) switch instruction {
			case Throw(_) | Call(_) | CallIndirect(_):
				return true;
			default:
		}
		return false;
	}

	/**
	 * Assigns the phis of block `target` (an index) their inputs from block `source` (an id), on the edge between them, which only
	 * that edge's control flow reaches. The copies are one parallel assignment: when a phi's input is another phi's
	 * output, as values swapped around a loop are, every input is read into a temporary before any phi is written.
	 */
	function emitEdgeCopies(body:Array<WasmInstruction>, source:Int, target:Int, values:Map<Int, Int>):Void {
		var sources:Array<Int> = [], destinations:Array<Int> = [], types:Array<IrType> = [];
		var row = ir.firstRow(target);
		while (row >= 0) {
			var output = ir.output(row);
			if (ir.opcode(row) == IrOpcode.Phi && !ir.valueType(output).match(Void))
				for (index in 0...ir.operandCount(row))
					if (ir.auxInt(row, index) == source) {
						var from = requiredLocal(values, ir.operand(row, index)), to = requiredLocal(values, output);
						if (from != to) {
							sources.push(from);
							destinations.push(to);
							types.push(ir.valueType(output));
						}
						break;
					}
			row = ir.nextRow(row);
		}
		var overlaps = false;
		for (destination in destinations)
			if (sources.indexOf(destination) >= 0)
				overlaps = true;
		if (!overlaps) {
			for (index in 0...sources.length)
				emit(body, [LocalGet(sources[index]), LocalSet(destinations[index])]);
			return;
		}
		var staged = [for (index in 0...sources.length) {
			var temporary = context.placement.allocate(context.representation.values.valueType(types[index]));
			emit(body, [LocalGet(sources[index]), LocalSet(temporary)]);
			temporary;
		}];
		for (index in 0...staged.length)
			emit(body, [LocalGet(staged[index]), LocalSet(destinations[index])]);
	}

	function lowerDispatcher(analysis:WasmCfgAnalysis,
			functions:Map<String, Int>,
			values:Map<Int, Int>,
			pc:Int,
			layout:WasmLayout,
			allocator:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [], blockIndex:Map<Int, Int> = [];
		var next = 0;
		for (id in analysis.graph.order) blockIndex.set(id, next++);
		var exceptionState = context.exceptionState,
			exceptionTag = exceptionState == null ? null : exceptionState.tag,
			usesWasmExceptions = exceptionState != null && exceptionTag != null;
		emit(body,
			[
				I32Const(requiredBlockIndex(blockIndex, ir.blockId(0))),
				LocalSet(pc)
			]);
		if (exceptionState != null) {
			emit(body, [I32Const(-1), LocalSet(exceptionState.handler)]);
		}
		emit(body, [Block(null), Loop(null)]);
		if (usesWasmExceptions) body.push(Try(null));
		else if (context.runtimeNeutral && exceptionState != null) emitPendingExceptionDispatch(body,
			pc,
			exceptionState);
		for (index in 0...analysis.graph.order.length) {
			var block = analysis.graph.indexOf(analysis.graph.order[index]);
			emit(body, [LocalGet(pc), I32Const(index), I32Eq, If(null)]);
			lowerBlock(body,
				block,
				values,
				functions,
				pc,
				analysis.graph,
				blockIndex,
				layout,
				allocator,
				globals,
				strings,
				methods,
				closureTypes);
			if (index < analysis.graph.order.length - 1) body.push(Else);
			else emit(body, [Else, Unreachable]);
		}
		for (_ in 0...analysis.graph.order.length) body.push(End);
		if (exceptionState == null || exceptionTag == null) {
			emit(body, [Br(0), End, End, Unreachable]);
		} else {
			emit(body, [Br(1), Catch(exceptionTag), LocalSet(exceptionState.exception)]);
			emit(body, [LocalGet(exceptionState.handler), I32Const(-1), I32Eq, If(null)]);
			emit(body, [LocalGet(exceptionState.exception), Throw(exceptionTag), Else]);
			var catches = [for (catchBlock in exceptionState.saved.keys()) catchBlock];
			catches.sort((left, right) -> left - right);
			for (catchBlock in catches) {
				emit(body,
					[
						LocalGet(exceptionState.handler),
						I32Const(requiredBlockIndex(blockIndex, catchBlock)),
						I32Eq,
						If(null)
					]);
				emit(body, [LocalGet(exceptionState.handler), LocalSet(pc)]);
				emit(body,
					[LocalGet(requiredLocal(exceptionState.saved, catchBlock)), LocalSet(exceptionState.handler)]);
				body.push(Else);
			}
			body.push(Unreachable);
			for (_ in catches) body.push(End);
			emit(body, [End, Br(1), End, End, End, Unreachable]);
		}
		return body;
	}

	function emitPendingExceptionDispatch(body:Array<WasmInstruction>,
			pc:Int,
			exceptionState:WasmFunctionExceptionState):Void {
		body.push(GlobalGet(requiredPendingExceptionFlag()));
		body.push(If(null));
		emit(body, [LocalGet(exceptionState.handler), I32Const(-1), I32Eq, If(null)]);
		emitPendingReturn(body, exceptionState);
		body.push(Else);
		emit(body,
			[
				GlobalGet(requiredPendingExceptionValue()),
				LocalSet(exceptionState.exception),
				I32Const(0),
				GlobalSet(requiredPendingExceptionFlag()),
				I32Const(0),
				GlobalSet(requiredPendingExceptionValue())
			]);
		var catches = [for (catchBlock in exceptionState.saved.keys()) catchBlock];
		catches.sort((left, right) -> left - right);
		for (index in 0...catches.length) {
			var catchBlock = catches[index];
			emit(body,
				[
					LocalGet(exceptionState.handler),
					I32Const(requiredBlockIndex(exceptionState.blocks, catchBlock)),
					I32Eq,
					If(null)
				]);
			emit(body,
				[
					LocalGet(exceptionState.handler),
					LocalSet(pc),
					LocalGet(requiredLocal(exceptionState.saved, catchBlock)),
					LocalSet(exceptionState.handler),
					Br(index + 3)
				]);
			body.push(Else);
		}
		body.push(Unreachable);
		for (_ in catches) body.push(End);
		body.push(End);
		body.push(End);
	}

	/** Neutral profile: returns with the pending exception no handler here catches, to the caller that checks for it. */
	function emitPendingReturn(body:Array<WasmInstruction>, exceptionState:WasmFunctionExceptionState):Void {
		restoreRoots(body);
		var returned = context.representation.model.pendingExceptionReturn(ir, context.valueLocals,
			exceptionState.exception, [
				GlobalGet(requiredPendingExceptionValue()),
				LocalSet(exceptionState.exception),
				I32Const(0),
				GlobalSet(requiredPendingExceptionFlag()),
				I32Const(0),
				GlobalSet(requiredPendingExceptionValue())
			]);
		emit(body, returned == null ? context.representation.values.zeroValue(IrTypeIds.type(ir.result)) : returned);
		body.push(Return);
	}

	function lowerBlock(body:Array<WasmInstruction>,
			block:Int,
			values:Map<Int, Int>,
			functions:Map<String, Int>,
			pc:Int,
			graph:IrBodyGraph,
			blockIndex:Map<Int, Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>):Void {
		var id = ir.blockId(block), dispatchIndex = requiredBlockIndex(blockIndex, id);
		// Every exception goes back to the dispatch loop, which this block's `if` is `dispatchIndex` levels into.
		context.exceptionDepth = dispatchIndex + 1;
		var terminator = ir.terminatorRow(block), row = ir.firstRow(block), index = 0;
		while (row >= 0 && row != terminator) {
			snapshotRoots(body, id, index);
			if (ir.opcode(row) != IrOpcode.Phi) {
				var start = body.length;
				lowerInstruction(body, row, values, functions, layout, allocator, globals, strings, methods,
					closureTypes,
					nonNull.has(row));
				if (context.runtimeNeutral && context.exceptionState != null && containsCall(body.slice(start)))
					emitPendingCallBranch(body);
			}
			row = ir.nextRow(row);
			index++;
		}
		if (terminator < 0) throw new InternalError('Missing terminator in Wasm block $id');
		row = terminator;
		switch ir.opcode(row) {
			case IrOpcode.Unreachable:
				body.push(Unreachable);
			case IrOpcode.Return:
				var value = ir.value(ir.operand(row, 0));
				restoreRoots(body);
				if (!value.type.match(Void)) body.push(LocalGet(requiredLocal(values, value.id)));
				body.push(Return);
			case IrOpcode.Throw, IrOpcode.Rethrow:
				var value = ir.operand(row, 0);
				if (context.runtimeNeutral && context.exceptionState != null) emitNeutralThrow(body,
					requiredLocal(values, value),
					context.exceptionDepth);
				else emitThrow(body, requiredLocal(values, value));
			case IrOpcode.Jump:
				jumpTo(body, pc, values, graph, blockIndex, id, ir.aux(row));
			case IrOpcode.Branch:
				var condition = ir.operand(row, 0);
				emit(body, [LocalGet(requiredLocal(values, condition)), If(null)]);
				jumpTo(body, pc, values, graph, blockIndex, id, ir.auxInt(row, 0));
				body.push(Else);
				jumpTo(body, pc, values, graph, blockIndex, id, ir.auxInt(row, 1));
				body.push(End);
			case IrOpcode.Switch:
				// A `br_table` on the value leaves block k of one per distinct successor; arm k, after that block's `end`,
				// sets the next block and leaves the outer block (the last arm falls out of it).
				var targets = [for (index in 2...ir.runLength(row)) ir.auxInt(row, index)],
					otherwise = ir.auxInt(row, 0),
					arms = IrSwitch.successors(targets, otherwise);
				if (arms.length == 1)
					jumpTo(body, pc, values, graph, blockIndex, id, arms[0]);
				else {
					body.push(Block(null));
					for (_ in 0...arms.length)
						body.push(Block(null));
					body.push(LocalGet(requiredLocal(values, ir.operand(row, 0))));
					body.push(BrTable([for (target in targets) arms.indexOf(target)], arms.indexOf(otherwise)));
					for (arm in 0...arms.length) {
						body.push(End);
						jumpTo(body, pc, values, graph, blockIndex, id, arms[arm]);
						if (arm + 1 < arms.length)
							body.push(Br(arms.length - 1 - arm));
					}
					body.push(End);
				}
			default:
				throw new InternalError('Wasm block $id ends in a row that is not a terminator');
		}
	}

	/** The dispatcher's jump from block `source` to block `target` (ids): the target's phis, then its index in `pc`. */
	function jumpTo(body:Array<WasmInstruction>, pc:Int, values:Map<Int, Int>, graph:IrBodyGraph,
			blockIndex:Map<Int, Int>, source:Int, target:Int):Void {
		emitEdgeCopies(body, source, graph.indexOf(target), values);
		emit(body, [I32Const(requiredBlockIndex(blockIndex, target)), LocalSet(pc)]);
	}

	function trapOrThrow(extraIfs:Int = 0):Array<WasmInstruction> {
		var tag = context.exceptionTag;
		if (tag != null) return context.representation.values.zeroValue(Dyn).concat([Throw(tag)]);
		if (!context.runtimeNeutral || context.exceptionState == null) return [Unreachable];
		return [
			I32Const(0),
			GlobalSet(requiredPendingExceptionValue()),
			I32Const(1),
			GlobalSet(requiredPendingExceptionFlag()),
			Br(context.exceptionDepth + extraIfs)
		];
	}

	/**
	 * The value `instruction` reads through, which Haxe checks for null before it reads, as HashLink does: a null value throws a
	 * catchable exception instead of reading address zero (wasm32) or trapping (Wasm GC). A method call and a receiver check
	 * check their receiver themselves. A value class instance is never null, and a scalar call's result fields are locals.
	 */
	function dereferencedValue(row:Int):Null<IrValue> {
		var value:Null<IrValue> = switch ir.opcode(row) {
			case IrOpcode.FieldGet if (ir.symbol(row).name != compiler.ir.names.IrReceiverCheck.CHECK_FIELD
				&& !StringTools.startsWith(ir.symbol(row).name, WasmScalarAbi.RESULT_FIELD_PREFIX)):
				ir.value(ir.operand(row, 0));
			case IrOpcode.FieldSet, IrOpcode.InstanceClosure, IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize,
				IrOpcode.IteratorNew, IrOpcode.EnumField:
				ir.value(ir.operand(row, 0));
			case IrOpcode.EnumIndex:
				ir.valueType(ir.operand(row, 0)).match(EnumTag(_)) ? null : ir.value(ir.operand(row, 0));
			case IrOpcode.Call if (ir.operandCount(row) == 1
				&& ir.symbol(row).name == compiler.ir.names.IrReceiverCheck.STRING_LENGTH):
				ir.value(ir.operand(row, 0));
			case IrOpcode.Call if (ir.operandCount(row) > 0
				&& compiler.ir.names.IrReceiverCheck.readsArray(ir.symbol(row).name)):
				ir.value(ir.operand(row, 0));
			default: null;
		};
		return value == null ? null : nullCheckable(value);
	}

	/** `value`, or null when it cannot be null: a value object is never null. */
	function nullCheckable(value:IrValue):Null<IrValue>
		return switch value.type {
			case Obj(name):
				var object = objectNamed(name);
				object != null && object.isValue ? null : value;
			default: value;
		};

	/** Throws when `value` is null (`trapOrThrow`). */
	function nullAccessCheck(value:IrValue, values:Map<Int, Int>):Array<WasmInstruction>
		return [
			LocalGet(requiredLocal(values, value.id)),
			context.representation.model.nullTest(value.type),
			If(null)
		].concat(trapOrThrow(1)).concat([End]);

	/** A Haxe throw: the module's exception tag when it has exceptions, otherwise a trap. */
	function emitThrow(body:Array<WasmInstruction>, valueLocal:Int):Void {
		var tag = context.exceptionTag;
		if (context.runtimeNeutral && context.exceptionState != null) emitNeutralThrow(body,
			valueLocal,
			context.exceptionDepth);
		else if (tag == null) body.push(Unreachable);
		else emit(body, [LocalGet(valueLocal), Throw(tag)]);
	}

	function emitNeutralThrow(body:Array<WasmInstruction>, valueLocal:Int, depth:Int):Void emit(body,
		[
			LocalGet(valueLocal),
			GlobalSet(requiredPendingExceptionValue()),
			I32Const(1),
			GlobalSet(requiredPendingExceptionFlag()),
			Br(depth)
		]);

	function emitPendingCallBranch(body:Array<WasmInstruction>):Void emit(body,
		[GlobalGet(requiredPendingExceptionFlag()), BrIf(context.exceptionDepth)]);

	function requiredPendingExceptionFlag():Int {
		if (context.pendingExceptionFlag == null)
			throw new InternalError("Runtime-neutral exception flag was not initialized");
		return context.pendingExceptionFlag;
	}

	function requiredPendingExceptionValue():Int {
		if (context.pendingExceptionValue == null)
			throw new InternalError("Runtime-neutral exception payload was not initialized");
		return context.pendingExceptionValue;
	}

	static function containsCall(instructions:Array<WasmInstruction>):Bool {
		for (instruction in instructions) switch instruction {
			case Call(_) | CallIndirect(_):
				return true;
			default:
		}
		return false;
	}

	function lowerInstruction(body:Array<WasmInstruction>,
			row:Int,
			values:Map<Int, Int>,
			functions:Map<String, Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:Map<String, Int>,
			strings:Map<String, Int>,
			methods:Map<String, String>,
			closureTypes:Map<String, WasmClosureTypes>,
			?knownNonNull:Bool = false):Void {
		var scalar = context.representation.model.scalarLocal(ir, row, values);
		if (scalar != null) {
			emit(body, scalar);
			return;
		}
		var dereferenced = knownNonNull ? null : dereferencedValue(row);
		if (dereferenced != null)
			emit(body, nullAccessCheck(dereferenced, values));
		var exceptionState = context.exceptionState;
		switch ir.opcode(row) {
			case IrOpcode.Phi:
			case IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch,
				IrOpcode.Switch:
				throw new InternalError('A terminator is lowered with its block, not as an instruction');
			case IrOpcode.ClassId, IrOpcode.ExactCast:
				throw new InternalError('internal error: ClassId and ExactCast are lowered by the interface dispatch (docs/design/INTERFACE_VALUES.md), which Wasm does not have yet');
			case IrOpcode.PointerOffset:
				var output = ir.value(ir.output(row)),
					pointer = ir.value(ir.operand(row, 0)),
					byteOffset = ir.value(ir.operand(row, 1));
				emit(body,
					[
						LocalGet(requiredLocal(values, pointer.id)),
						LocalGet(requiredLocal(values, byteOffset.id)),
						I32Add,
						LocalSet(requiredLocal(values, output.id))
					]);
			case IrOpcode.MemoryLoad:
				var output = ir.value(ir.output(row)),
					pointer = ir.value(ir.operand(row, 0)),
					size = ir.aux(row) >> 1,
					signed = ir.aux(row) & 1 != 0;
				var load:Array<WasmInstruction> = switch output.type {
					case F32:
						[F32Load(0)];
					case F64:
						[F64Load(0)];
					case I64:
						[I64Load(0)];
					default:
						switch size {
							case 1:
								[signed ? I32Load8S(0) : I32Load8U(0)];
							case 2:
								[signed ? I32Load16S(0) : I32Load16U(0)];
							case 4:
								[I32Load(0)];
							default:
								throw new InternalError('Unsupported Wasm raw memory load size $size');
						};
				};
				emit(body,
					[LocalGet(requiredLocal(values,
					pointer.id))].concat(load).concat([LocalSet(requiredLocal(values, output.id))]));
			case IrOpcode.SpanGet:
				// A span is native memory, which Wasm does not have yet (`runtime.memory.Span`).
				throw new InternalError("A span read reached Wasm, where runtime.memory.Span is left out (@:only(hl))");
			case IrOpcode.MemoryStore:
				var pointer = ir.value(ir.operand(row, 0)), value = ir.value(ir.operand(row, 1)), size = ir.aux(row);
				var store:Array<WasmInstruction> = switch value.type {
					case F32:
						[F32Store(0)];
					case F64:
						[F64Store(0)];
					case I64:
						[I64Store(0)];
					default:
						switch size {
							case 1:
								[I32Store8(0)];
							case 2:
								[I32Store16(0)];
							case 4:
								[I32Store(0)];
							default:
								throw new InternalError('Unsupported Wasm raw memory store size $size');
						};
				};
				emit(body,
					[LocalGet(requiredLocal(values, pointer.id)),
					LocalGet(requiredLocal(values, value.id))].concat(store));
			case IrOpcode.ConstInt:
				var output = ir.value(ir.output(row)), value = ir.aux(row);
				emit(body, [(switch (output.type) {
					case I64:
						true;
					default:
						false;
				}) ? I64Const(value) : I32Const(value), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.ConstBool:
				var output = ir.value(ir.output(row)), value = ir.aux(row) != 0;
				emit(body, [I32Const(value ? 1 : 0), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.ConstFloat:
				var output = ir.value(ir.output(row)), value = ir.float(row);
				emit(body, [
					output.type.match(F32) ? F32Const(value) : F64Const(value),
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.ConstNull if (ir.valueType(ir.output(row)).match(EnumTag(_))):
				emit(body, [I32Const(0), LocalSet(requiredLocal(values, ir.output(row)))]);
			case IrOpcode.ConstNull:
				var output = ir.value(ir.output(row));
				emit(body, context.representation.values.nullValue(output.type, requiredLocal(values, output.id)));
			case IrOpcode.ConstVoid:
			case IrOpcode.TypeValue:
				var output = ir.value(ir.output(row)), type = ir.typeOperand(row);
				emit(body, [I32Const(typeId(type)), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.ToDyn:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.values.toDynamic(value,
					requiredLocal(values, output.id),
					requiredLocal(values, value.id));
				if (emitIfHandled(body, represented)) {} else emit(body,
					boxedValue(value.type, requiredLocal(values, value.id), requiredLocal(values, output.id),
					allocator));
			case IrOpcode.SafeCast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.values.safeCast(output,
					value,
					requiredLocal(values, output.id),
					requiredLocal(values, value.id));
				if (emitIfHandled(body, represented)) {} else switch output.type {
					case Function(_, _) if (context.representation.model.closureCastName(output.type) != null
						&& functions.exists(context.representation.model.closureCastName(output.type))):
						// A closure created with another representation is adapted (WasmLinearClosureAdapters).
						emit(body,
							[
								LocalGet(requiredLocal(values, value.id)),
								Call(WasmModuleSupport.requiredFunctionIndex(functions,
									context.representation.model.closureCastName(output.type))),
								LocalSet(requiredLocal(values, output.id))
							]);
					case Function(_, _) if (context.representation.model.closureCastName(output.type) != null):
						throw new InternalError('Missing reachable Wasm32 closure cast helper for ${Std.string(output.type)}');
					case I32, F64 if ((switch (value.type) {
						case Dyn:
							true;
						default:
							false;
					})):
					// Any boxed number converts to Int or Float, as on HashLink: JSON gives an Int box for a whole number.
					emit(body,
						dynamicNumber(output.type, requiredLocal(values, value.id), requiredLocal(values, output.id)));
					case F32 if (value.type.match(Dyn)):
						// Any boxed number, rounded to Float32.
						emit(body,
							dynamicNumber(F32, requiredLocal(values, value.id), requiredLocal(values, output.id)));
					case I64 if (value.type.match(Dyn)):
						// Any boxed integer, or a Float truncated, as on HashLink: a UInt32 box holds its Int64.
						emit(body,
							dynamicNumber(I64, requiredLocal(values, value.id), requiredLocal(values, output.id)));
					case Bool if ((switch (value.type) {
						case Dyn:
							true;
						default:
							false;
					})): emit(body,
						[
							LocalGet(requiredLocal(values, value.id)),
							I32Load(0),
							I32Const(typeId(output.type)),
							I32Eq,
							If(null),
							LocalGet(requiredLocal(values, value.id)),
							load(output.type, WasmLayout.DYN_PAYLOAD_OFFSET),
							LocalSet(requiredLocal(values, output.id)),
							Else,
							Unreachable,
							End
						]);
					case RawPtr | TypeRef | Abstract("native_callback") if ((switch (value.type) {
						case Dyn:
							true;
						default:
							false;
					})): var source = requiredLocal(values, value.id), destination = requiredLocal(values, output.id);
					emit(body,
						[
							LocalGet(source),
							I32Eqz,
							If(null),
							I32Const(0),
							LocalSet(destination),
							Else,
							LocalGet(source),
							I32Const(1),
							I32And,
							If(null)
						].concat(trapOrThrow(2)).concat([
							End,
							LocalGet(source),
							I32Load(0),
							I32Const(typeId(output.type)),
							I32Eq,
							If(null),
							LocalGet(source),
							I32Load(WasmLayout.DYN_PAYLOAD_OFFSET),
							LocalSet(destination),
							Else
						]).concat(trapOrThrow(2)).concat([
							End,
							End
						]));
					default:
						emit(body, [
							LocalGet(requiredLocal(values, value.id)),
							LocalSet(requiredLocal(values, output.id))
						]);
				}
			case IrOpcode.BeginTry:
				var catchBlock = ir.auxInt(row, 0);
				if (exceptionState == null)
					throw new InternalError('Wasm exception lowering has no active exception state');
				var saved = requiredLocal(exceptionState.saved, catchBlock),
					target = requiredBlockIndex(exceptionState.blocks,
						catchBlock);
				emit(body,
					[
						LocalGet(exceptionState.handler),
						LocalSet(saved),
						I32Const(target),
						LocalSet(exceptionState.handler)
					]);
			case IrOpcode.EndTry:
				var catchBlock = ir.auxInt(row, 0);
				if (exceptionState == null)
					throw new InternalError('Wasm exception lowering has no active exception state');
				var saved = requiredLocal(exceptionState.saved, catchBlock);
				emit(body, [LocalGet(saved), LocalSet(exceptionState.handler)]);
			case IrOpcode.Catch:
				var output = ir.value(ir.output(row));
				if (exceptionState == null)
					throw new InternalError('Wasm exception lowering has no active exception state');
				emit(body, [LocalGet(exceptionState.exception), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.GlobalGet:
				var output = ir.value(ir.output(row)), name = ir.symbol(row).name;
				var global = globals.get(name);
				if (global == null) throw new InternalError('Wasm global "$name" is not declared');
				emit(body, [GlobalGet(global), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.TypeDescriptor:
				var output = ir.value(ir.output(row)), declaration = ir.symbol(row).name;
				var name = compiler.ir.passes.objects.IrTypeDescriptors.global(declaration), global = globals.get(name);
				if (global == null) throw new InternalError('Wasm global "$name" is not declared');
				emit(body, [GlobalGet(global), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.GlobalSet:
				var name = ir.symbol(row).name, value = ir.value(ir.operand(row, 0));
				var global = globals.get(name);
				if (global == null) throw new InternalError('Wasm global "$name" is not declared');
				emit(body, [LocalGet(requiredLocal(values, value.id)), GlobalSet(global)]);
			case IrOpcode.StaticClosure:
				var output = ir.value(ir.output(row)), name = ir.symbol(row);
				var functionIndex = functions.get(name.name);
				if (functionIndex == null) throw new InternalError('Wasm closure target "$name" is not emitted');
				var tableSlot = context.tableSlots.get(name.name);
				if (tableSlot == null) throw new InternalError('Wasm closure target "$name" has no stable table slot');
				var calls = context.representation.calls,
					represented = calls == null ? UseDefault : calls.staticClosure(name.name,
						output.type,
						context.tableSlots,
						requiredLocal(values, output.id));
				if (emitIfHandled(body, represented)) {} else {
					var descriptor = context.representation.model.staticClosureDescriptor(name.name, output.type);
					if (descriptor == null) throw new InternalError('Missing static closure descriptor for $name');
					emit(body, [I32Const(descriptor | 1), LocalSet(requiredLocal(values, output.id))]);
				}
			case IrOpcode.CallClosure:
				var output = ir.value(ir.output(row)),
					closure = ir.value(ir.operand(row, 0)),
					arguments = ir.operandValues(row, 1);
				var typeInfo = closureTypes.get(compiler.ir.model.IrTypeIdentity.text(closure.type));
				if (typeInfo == null)
					throw new InternalError('Wasm closure type ${Std.string(closure.type)} has no indirect signature');
				var model = context.representation.model;
				if (model.hasScalarClosure(closure.type)) {
					if (typeInfo.instanceType == null) throw new InternalError("Scalar closure has no instance ABI");
					emit(body,
						model.scalarClosureCall(closure.type, typeInfo.staticType, typeInfo.instanceType,
						requiredLocal(values,
						closure.id), output, (switch (output.type) {
							case Void:
								true;
							default:
								false;
						}) ? -1 : requiredLocal(values, output.id),
							[for (argument in arguments) requiredLocal(values, argument.id)]));
					return;
				}
				var calls = context.representation.calls,
					instanceType = typeInfo.instanceType,
					destination = (switch (output.type) {
						case Void:
							true;
						default:
							false;
					}) ? -1 : requiredLocal(values, output.id),
						represented = calls == null ? UseDefault : calls.callClosure(typeInfo.staticType,
						instanceType,
						arguments,
						requiredLocal(values, closure.id),
						destination,
						[for (argument in arguments) requiredLocal(values, argument.id)]);
				if (emitIfHandled(body, represented)) {} else if (instanceType == null) {
					for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
					body.push(LocalGet(requiredLocal(values, closure.id)));
					body.push(I32Const(-2));
					body.push(I32And);
					body.push(I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET));
					body.push(CallIndirect(typeInfo.staticType));
					if ((switch (output.type) {
						case Void:
							false;
						default:
							true;
					})) body.push(LocalSet(requiredLocal(values, output.id)));
				} else {
					body.push(LocalGet(requiredLocal(values, closure.id)));
					body.push(I32Const(1));
					body.push(I32And);
					body.push(If(null));
					for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
					body.push(LocalGet(requiredLocal(values, closure.id)));
					body.push(I32Const(-2));
					body.push(I32And);
					body.push(I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET));
					body.push(CallIndirect(typeInfo.staticType));
					if ((switch (output.type) {
						case Void:
							false;
						default:
							true;
					})) body.push(LocalSet(requiredLocal(values, output.id)));
					body.push(Else);
					body.push(LocalGet(requiredLocal(values, closure.id)));
					body.push(I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET));
					for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
					body.push(LocalGet(requiredLocal(values, closure.id)));
					body.push(I32Load(WasmLayout.CLOSURE_FUNCTION_OFFSET));
					body.push(CallIndirect(instanceType));
					if ((switch (output.type) {
						case Void:
							false;
						default:
							true;
					})) body.push(LocalSet(requiredLocal(values, output.id)));
					body.push(End);
				}
			case IrOpcode.InstanceClosure:
				var output = ir.value(ir.output(row)), name = ir.symbol(row), receiver = ir.value(ir.operand(row, 0));
				var functionIndex = functions.get(name.name);
				if (functionIndex == null)
					throw new InternalError('Wasm instance closure target "$name" is not emitted');
				var tableSlot = context.tableSlots.get(name.name);
				if (tableSlot == null)
					throw new InternalError('Wasm instance closure target "$name" has no stable table slot');
				var calls = context.representation.calls,
					represented = calls == null ? UseDefault : calls.instanceClosure(name.name,
						output.type,
						context.tableSlots,
						requiredLocal(values, receiver.id),
						requiredLocal(values, output.id));
				if (emitIfHandled(body, represented)) {} else {
					var signature:Null<Int> = name.name == WasmDynamicCalls.VARARGS_TARGET
						? -1 : context.representation.model.closureSignatureId(output.type);
					if (signature == null)
						throw new InternalError("Missing Wasm32 closure signatures");
					emit(body,
						[
							I32Const(WasmLayout.CLOSURE_SIZE),
							Call(allocator),
							LocalTee(requiredLocal(values, output.id)),
							I32Const(WasmLayout.CLOSURE_TYPE_ID),
							I32Store(0),
							LocalGet(requiredLocal(values, output.id)),
							I32Const(signature),
							I32Store(WasmLayout.CLOSURE_SIGNATURE_OFFSET),
							LocalGet(requiredLocal(values, output.id)),
							I32Const(tableSlot),
							I32Store(WasmLayout.CLOSURE_FUNCTION_OFFSET),
							LocalGet(requiredLocal(values, output.id)),
							LocalGet(requiredLocal(values, receiver.id)),
							I32Store(WasmLayout.CLOSURE_RECEIVER_OFFSET)
						]);
				}
			case IrOpcode.Upcast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				// Object types declare their base class as their supertype.
				emit(body, [LocalGet(requiredLocal(values, value.id)), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.ToVirtual:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.values.toVirtual(value,
					requiredLocal(values, output.id),
					requiredLocal(values, value.id));
				if (emitIfHandled(body, represented)) {} else emit(body, [
					LocalGet(requiredLocal(values, value.id)),
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.MethodCall:
				var output = ir.value(ir.output(row)),
					object = ir.value(ir.operand(row, 0)),
					methodName = IrSymbol.at(ir.aux(row) >> 1).name,
					arguments = ir.operandValues(row, 1);
				// Dispatch must fail as a Haxe exception before reading the receiver's type or calling its method.
				if (!knownNonNull) emit(body, nullAccessCheck(object, values));
				var model = context.representation.model;
				if (model.hasScalarVirtual(object.type, methodName)) {
					emit(body, model.scalarVirtualCall(object,
						methodName, requiredLocal(values, object.id), output, (switch (output.type) {
							case Void:
								true;
							default:
								false;
						}) ? -1 : requiredLocal(values, output.id), arguments,
							[for (argument in arguments) requiredLocal(values,
							argument.id)]));
					return;
				}
				switch object.type {
					case Obj(objectName):
						var targets = classVirtualTargets(context.program,
							objectName, methodName, functions),
							calls = context.representation.calls,
							represented = targets.length == 0 || calls == null ? UseDefault : calls.virtualCall(output,
								object, arguments, targets, requiredLocal(values,
								object.id), (switch (output.type) {
									case Void:
										true;
									default:
										false;
								}) ? -1 : requiredLocal(values,
									output.id), [for (argument in arguments) requiredLocal(values, argument.id)]);
						if (emitIfHandled(body, represented)) {} else if (targets.length == 0) {
							var functionName = findMethod(context.program,
								objectName, methodName),
								functionIndex = functionName == null ? null : functions.get(functionName);
							if (functionIndex == null) {
								// Dispatch reaches the methods of constructed classes only (IrReachability): no class that could receive
								// this call has an instance, so like an interface method without an implementation it traps.
								body.push(Unreachable);
							} else {
								body.push(LocalGet(requiredLocal(values, object.id)));
								for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
								body.push(Call(functionIndex));
								if ((switch (output.type) {
									case Void:
										false;
									default:
										true;
								})) body.push(LocalSet(requiredLocal(values, output.id)));
							}
						} else {
							for (index in 0...targets.length) {
								var target = targets[index];
								emit(body,
									[
										LocalGet(requiredLocal(values, object.id)),
										I32Load(0),
										I32Const(typeId(Obj(target.typeName))),
										I32Eq,
										If(null),
										LocalGet(requiredLocal(values, object.id))
									]);
								for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
								body.push(Call(target.functionIndex));
								if ((switch (output.type) {
									case Void:
										false;
									default:
										true;
								})) body.push(LocalSet(requiredLocal(values, output.id)));
								if (index < targets.length - 1) body.push(Else);
								else emit(body, [Else, Unreachable]);
							}
							for (_ in targets) body.push(End);
						}
					case Virtual(interfaceName):
						var targets = virtualTargets(context.program, interfaceName, methodName, functions);
						if (targets.length == 0) {
							// The closed-world program contains no concrete implementation for
							// this interface method. Preserve the language's invalid-dispatch
							// trap without requiring an otherwise-unused implementation class.
							body.push(Unreachable);
						}
						var calls = context.representation.calls,
							represented = calls == null ? UseDefault : calls.virtualCall(output,
								object, arguments, targets, requiredLocal(values,
								object.id), (switch (output.type) {
									case Void:
										true;
									default:
										false;
								}) ? -1 : requiredLocal(values,
									output.id), [for (argument in arguments) requiredLocal(values, argument.id)]);
						if (emitIfHandled(body, represented)) {} else {
							for (index in 0...targets.length) {
								var target = targets[index];
								emit(body,
									[
										LocalGet(requiredLocal(values, object.id)),
										I32Load(0),
										I32Const(typeId(Obj(target.typeName))),
										I32Eq,
										If(null),
										LocalGet(requiredLocal(values, object.id))
									]);
								for (argumentIndex in 0...arguments.length) emit(body,
									adaptInterfaceValue(arguments[argumentIndex].type,
									target.argumentTypes[argumentIndex + 1],
									requiredLocal(values, arguments[argumentIndex].id),
									allocator,
									index + 1));
								body.push(Call(target.functionIndex));
								if ((switch (output.type) {
									case Void:
										false;
									default:
										true;
								})) {
									var result = context.placement
										.allocate(WasmModuleSupport.requireValueType(target.resultType));
									body.push(LocalSet(result));
									emit(body, adaptInterfaceValue(target.resultType, output.type, result, allocator,
										index + 1));
									body.push(LocalSet(requiredLocal(values, output.id)));
								}
								if (index < targets.length - 1) body.push(Else);
								else emit(body, [Else, Unreachable]);
							}
							for (_ in targets) body.push(End);
						}
					default:
						throw new InternalError('Wasm method call requires an object or virtual receiver');
				}
			case IrOpcode.ConstString:
				var output = ir.value(ir.output(row)), value = ir.string(row);
				var represented = context.representation.values.constantString(value,
					requiredLocal(values, output.id), strings);
				if (emitIfHandled(body, represented)) {} else {
					var pointer = strings.get(value);
					if (pointer == null)
						throw new InternalError('Wasm string literal was not placed in a data segment');
					emit(body, [I32Const(pointer), LocalSet(requiredLocal(values, output.id))]);
				}
			case IrOpcode.StaticDataAddress:
				var output = ir.value(ir.output(row)),
					bytes = [for (index in 1...ir.runLength(row)) ir.auxInt(row, index)];
				var address = context.staticDataAddresses.get(WasmModuleSupport.staticDataKey(bytes));
				if (address == null)
					throw new InternalError("Wasm static data address was not placed in the data section");
				emit(body, [I32Const(address), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.MakeEnum if (ir.valueType(ir.output(row)).match(EnumTag(_))):
				emit(body, [I32Const(ir.auxInt(row, 1) + 1), LocalSet(requiredLocal(values, ir.output(row)))]);
			case IrOpcode.MakeEnum:
				var output = ir.value(ir.output(row)),
					typeName = IrSymbol.at(ir.auxInt(row, 0)).name,
					constructor = ir.auxInt(row, 1),
					arguments = ir.operandValues(row, 0);
				var represented = context.representation.aggregates.makeEnum(typeName,
					constructor,
					arguments,
					requiredLocal(values, output.id),
					[for (argument in arguments) requiredLocal(values, argument.id)]);
				if (emitIfHandled(body, represented)) {} else {
					var enumLayout = layout.enumType(typeName);
					var cache:Null<Int> = arguments.length == 0 ? WasmModuleSupport.requiredGlobal(globals,
						WasmModuleSupport.enumCaseKey(typeName, constructor)) : null;
					if (cache != null) {
						emit(body, [GlobalGet(cache), LocalTee(requiredLocal(values, output.id)), I32Eqz, If(null)]);
					}
					emit(body,
						[
							I32Const(enumLayout.size),
							Call(allocator),
							LocalTee(requiredLocal(values, output.id)),
							I32Const(typeId(Enum(typeName))),
							I32Store(0),
							LocalGet(requiredLocal(values, output.id)),
							I32Const(constructor),
							I32Store(WasmLayout.HEADER_SIZE)
						]);
					var offset = WasmLayout.HEADER_SIZE + 4;
					for (argument in arguments) {
						offset = align(offset, WasmLayout.alignmentOf(argument.type));
						emit(body,
							[
								LocalGet(requiredLocal(values, output.id)),
								I32Const(offset),
								I32Add,
								LocalGet(requiredLocal(values, argument.id)),
								store(argument.type, 0)
							]);
						offset += WasmLayout.sizeOf(argument.type);
					}
					if (cache != null) emit(body, [LocalGet(requiredLocal(values, output.id)), GlobalSet(cache), End]);
				}
			case IrOpcode.EnumIndex if (ir.valueType(ir.operand(row, 0)).match(EnumTag(_))):
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body,
					[LocalGet(requiredLocal(values, value.id)), I32Eqz, If(null)].concat(trapOrThrow(1)).concat([
						End,
						LocalGet(requiredLocal(values, value.id)),
						I32Const(1),
						I32Sub,
						LocalSet(requiredLocal(values, output.id))
					]));
			case IrOpcode.EnumIndex:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var represented = context.representation.aggregates.enumIndex(value,
					requiredLocal(values, output.id),
					requiredLocal(values, value.id));
				if (emitIfHandled(body, represented)) {} else emit(body,
					[
						LocalGet(requiredLocal(values, value.id)),
						I32Load(WasmLayout.HEADER_SIZE),
						LocalSet(requiredLocal(values, output.id))
					]);
			case IrOpcode.EnumField:
				var output = ir.value(ir.output(row)),
					value = ir.value(ir.operand(row, 0)),
					constructor = ir.auxInt(row, 0),
					field = ir.auxInt(row, 1);
				var represented = context.representation.aggregates.enumField(value,
					constructor,
					field,
					requiredLocal(values, output.id),
					requiredLocal(values, value.id));
				if (emitIfHandled(body, represented)) {} else {
					var enumType = switch value.type {
						case Enum(name):
							name;
						default:
							throw new InternalError('Wasm enum field access requires an enum value, got ${Std.string(value.type)}');
					};
					var fieldLayout = layout.enumField(enumType, constructor, field);
					emit(body,
						[
							LocalGet(requiredLocal(values, value.id)),
							I32Const(fieldLayout.offset),
							I32Add,
							load(IrTypeTools.valueType(fieldLayout.type), 0),
							LocalSet(requiredLocal(values, output.id))
						]);
				}
			case IrOpcode.IntToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body, [LocalGet(requiredLocal(values, value.id)), (switch (value.type) {
					case I64:
						true;
					default:
						false;
				}) ? F64ConvertI64S : F64ConvertI32S, LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.IntToInt64:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body,
					[
						LocalGet(requiredLocal(values, value.id)),
						I64ExtendI32S,
						LocalSet(requiredLocal(values, output.id))
					]);
			case IrOpcode.Int64ToInt:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body, [
					LocalGet(requiredLocal(values, value.id)),
					I32WrapI64,
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.Int64ToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body,
					[
						LocalGet(requiredLocal(values, value.id)),
						F64ConvertI64S,
						LocalSet(requiredLocal(values, output.id))
					]);
			case IrOpcode.UnsignedToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body, [
					LocalGet(requiredLocal(values, value.id)),
					value.type.match(I64) ? F64ConvertI64U : F64ConvertI32U,
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.FloatToInt:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body,
					[LocalGet(requiredLocal(values, value.id))].concat(value.type.match(F32) ? [F64PromoteF32] : [])
					.concat([I32FromF64, LocalSet(requiredLocal(values, output.id))]));
			case IrOpcode.FloatToFloat:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var conversion:Array<WasmInstruction> = switch [value.type, output.type] {
					case [F64, F32]: [F32DemoteF64];
					case [F32, F64]: [F64PromoteF32];
					default: [];
				};
				emit(body,
					[LocalGet(requiredLocal(values, value.id))].concat(conversion)
					.concat([LocalSet(requiredLocal(values,
					output.id))]));
			case IrOpcode.NewObject:
				var output = ir.value(ir.output(row)), typeName = ir.symbol(row).name;
				emit(body, context.representation.aggregates.newObject(typeName, requiredLocal(values, output.id)));
			case IrOpcode.ValueInit:
				var output = ir.value(ir.output(row));
				emit(body,
					context.representation.aggregates
					.newObject(compiler.ir.model.IrTypeTools.valueObjectName(output.type),
					requiredLocal(values, output.id)));
			case IrOpcode.FieldGet if (ir.symbol(row).name == compiler.ir.names.IrReceiverCheck.CHECK_FIELD):
				var output = ir.value(ir.output(row)), object = ir.value(ir.operand(row, 0));
				var check:Array<WasmInstruction> = [
					LocalGet(requiredLocal(values, object.id)),
					context.representation.model.nullTest(object.type),
					If(null)
				];
				check = check.concat(trapOrThrow(1)).concat([
					End,
					I32Const(0),
					LocalSet(requiredLocal(values, output.id))
				]);
				emit(body, check);
			case IrOpcode.FieldGet:
				var output = ir.value(ir.output(row)),
					object = ir.value(ir.operand(row, 0)),
					fieldName = ir.symbol(row).name;
				emit(body,
					context.representation.aggregates.fieldGet(object,
					fieldName,
					requiredLocal(values, output.id),
					requiredLocal(values, object.id)));
			case IrOpcode.FieldSet:
				var object = ir.value(ir.operand(row, 0)),
					fieldName = ir.symbol(row).name,
					value = ir.value(ir.operand(row, 1));
				emit(body,
					context.representation.aggregates.fieldSet(object,
					fieldName,
					requiredLocal(values, object.id),
					requiredLocal(values, value.id)));
			case IrOpcode.ArrayGet:
				var output = ir.value(ir.output(row)),
					array = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1));
				var represented = context.representation.aggregates.arrayGet(array,
					index,
					requiredLocal(values, output.id),
					requiredLocal(values, array.id),
					requiredLocal(values, index.id));
				if (emitIfHandled(body, represented)) {} else {
					var element = arrayElement(array), stride = WasmLayout.arrayStride(element);
					// A length is never negative, so one unsigned compare also rejects a negative index.
					var arrayBody:Array<WasmInstruction> = [
						LocalGet(requiredLocal(values, index.id)),
						LocalGet(requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						I32LtU,
						If(null),
						LocalGet(requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(requiredLocal(values, index.id)),
						I32Const(stride),
						I32Mul,
						I32Add,
						WasmLinearArrays.arrayLoad(element, 0),
						LocalSet(requiredLocal(values, output.id)),
						Else
					];
					arrayBody = arrayBody.concat(trapOrThrow(1));
					arrayBody.push(End);
					emit(body, arrayBody);
				}
			case IrOpcode.ArraySet:
				var array = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1)),
					value = ir.value(ir.operand(row, 2));
				var represented = context.representation.aggregates.arraySet(array,
					index,
					value,
					requiredLocal(values, array.id),
					requiredLocal(values, index.id),
					requiredLocal(values, value.id));
				if (emitIfHandled(body, represented)) {} else {
					var element = arrayElement(array), stride = WasmLayout.arrayStride(element);
					// In range first, by one unsigned compare; past the end grows the array, and only there can the index
					// still be negative.
					var arrayBody:Array<WasmInstruction> = [
						LocalGet(requiredLocal(values, index.id)),
						LocalGet(requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						I32LtU,
						If(null),
						LocalGet(requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(requiredLocal(values, index.id)),
						I32Const(stride),
						I32Mul,
						I32Add,
						LocalGet(requiredLocal(values, value.id)),
						WasmLinearArrays.arrayStore(element, 0),
						Else,
						LocalGet(requiredLocal(values, index.id)),
						I32Const(0),
						I32LtS,
						If(null)
					];
					arrayBody = arrayBody.concat(trapOrThrow(2));
					arrayBody = arrayBody.concat([
						End,
						LocalGet(requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						LocalSet(context.arrayTemps.len),
						LocalGet(requiredLocal(values,
							index.id)),
						I32Const(1),
						I32Add,
						LocalSet(context.arrayTemps.required),
						LocalGet(context.arrayTemps.required),
						LocalGet(requiredLocal(values,
							array.id)),
						I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET),
						I32LeS,
						If(null),
						Else,
						LocalGet(requiredLocal(values,
							array.id)),
						I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET),
						I32Const(2),
						I32Mul,
						LocalSet(context.arrayTemps.capacity),
						LocalGet(context.arrayTemps.capacity),
						LocalGet(context.arrayTemps.required),
						I32LtS,
						If(null),
						LocalGet(context.arrayTemps.required),
						LocalSet(context.arrayTemps.capacity),
						End,
						LocalGet(context.arrayTemps.capacity),
						I32Const(stride),
						I32Mul,
						Call(allocator),
						LocalSet(context.arrayTemps.data),
						LocalGet(context.arrayTemps.data),
						LocalGet(requiredLocal(values,
							array.id)),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(context.arrayTemps.len),
						I32Const(stride),
						I32Mul,
						MemoryCopy,
						LocalGet(requiredLocal(values,
							array.id)),
						LocalGet(context.arrayTemps.data),
						I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(requiredLocal(values,
							array.id)),
						LocalGet(context.arrayTemps.capacity),
						I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
						End,
						Block(null),
						Loop(null),
						LocalGet(context.arrayTemps.len),
						LocalGet(context.arrayTemps.required),
						I32LtS,
						If(null),
						LocalGet(requiredLocal(values,
							array.id)),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(context.arrayTemps.len),
						I32Const(stride),
						I32Mul,
						I32Add,
						WasmLinearArrays.arrayZero(element),
						WasmLinearArrays.arrayStore(element, 0),
						LocalGet(context.arrayTemps.len),
						I32Const(1),
						I32Add,
						LocalSet(context.arrayTemps.len),
						Br(1),
						Else,
						Br(2),
						End,
						End,
						End,
						LocalGet(requiredLocal(values,
							array.id)),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(requiredLocal(values,
							index.id)),
						I32Const(stride),
						I32Mul,
						I32Add,
						LocalGet(requiredLocal(values,
							value.id)),
						WasmLinearArrays.arrayStore(element,
							0),
						LocalGet(requiredLocal(values,
							array.id)),
						LocalGet(context.arrayTemps.required),
						I32Store(WasmLayout.ARRAY_LENGTH_OFFSET),
						End
					]);
					emit(body, arrayBody);
				}
			case IrOpcode.ArraySize:
				var output = ir.value(ir.output(row)), array = ir.value(ir.operand(row, 0));
				var represented = context.representation.aggregates.arraySize(array,
					requiredLocal(values, output.id),
					requiredLocal(values, array.id));
				if (emitIfHandled(body, represented)) {} else emit(body,
					[
						LocalGet(requiredLocal(values, array.id)),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						LocalSet(requiredLocal(values, output.id))
					]);
			case IrOpcode.IteratorNew:
				lowerIteratorNew(body, ir.value(ir.output(row)), ir.value(ir.operand(row, 0)), values, allocator);
			case IrOpcode.IteratorHasNext:
				var output = ir.value(ir.output(row)), iterator = ir.value(ir.operand(row, 0));
				var iteratorLocal = requiredLocal(values,
					iterator.id),
					represented = context.representation.aggregates.iteratorHasNext(iterator,
						requiredLocal(values, output.id),
						iteratorLocal);
				if (emitIfHandled(body, represented)) {} else {
					var arrayOffset = WasmLayout.ITERATOR_ARRAY_OFFSET,
						positionOffset = WasmLayout.ITERATOR_POSITION_OFFSET;
					emit(body,
						[
							LocalGet(iteratorLocal),
							I32Eqz,
							If(I32),
							I32Const(0),
							Else,
							LocalGet(iteratorLocal),
							I32Load(arrayOffset),
							I32Eqz,
							If(I32),
							I32Const(0),
							Else,
							LocalGet(iteratorLocal),
							I32Load(positionOffset),
							LocalGet(iteratorLocal),
							I32Load(arrayOffset),
							I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
							I32LtS,
							End,
							End,
							LocalSet(requiredLocal(values, output.id))
						]);
				}
			case IrOpcode.IteratorNext:
				var output = ir.value(ir.output(row)), iterator = ir.value(ir.operand(row, 0));
				var iteratorLocal = requiredLocal(values,
					iterator.id),
					represented = context.representation.aggregates.iteratorNext(iterator,
						output,
						requiredLocal(values, output.id),
						iteratorLocal);
				if (emitIfHandled(body, represented)) {} else {
					var arrayOffset = WasmLayout.ITERATOR_ARRAY_OFFSET,
						positionOffset = WasmLayout.ITERATOR_POSITION_OFFSET,
						// An iterator walks its array's storage, which a sized integer keeps at its own width.
						element = switch iterator.type {
							case Iterator(stored): stored;
							default: output.type;
						},
							stride = WasmLayout.arrayStride(element),
							outputLocal = requiredLocal(values,
							output.id);
					var iteratorBody:Array<WasmInstruction> = [LocalGet(iteratorLocal), I32Eqz, If(null)];
					iteratorBody = iteratorBody.concat(trapOrThrow(1));
					iteratorBody = iteratorBody.concat([
						Else,
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Eqz,
						If(null)
					]);
					iteratorBody = iteratorBody.concat(trapOrThrow(2));
					iteratorBody = iteratorBody.concat([
						Else,
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
						I32LtS,
						If(null)
					]);
					// Dynamic iterators may walk storage of any element type; read it like Array<Dynamic>. Without
					// dynamic array views every array an iterator walks as Dynamic stores references.
					var readAny = (switch (output.type) {
						case Dyn:
							true;
						default:
							false;
					}) && WasmModuleSupport.declaresNative(context.program, "__array_get_any")
						? context.representation.model.runtimeFunction("__array_get_any") : null;
					iteratorBody = iteratorBody.concat(readAny != null ? [
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						Call(readAny)
					] : [
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						I32Const(stride),
						I32Mul,
						I32Add,
						WasmLinearArrays.arrayLoad(element, 0)
					]);
					iteratorBody = iteratorBody.concat([
						LocalSet(outputLocal),
						LocalGet(iteratorLocal),
						LocalGet(iteratorLocal),
						I32Load(positionOffset),
						I32Const(1),
						I32Add,
						I32Store(positionOffset),
						Else
					]);
					iteratorBody = iteratorBody.concat(trapOrThrow(3));
					iteratorBody = iteratorBody.concat([End, End, End]);
					emit(body, iteratorBody);
				}
			case IrOpcode.Add:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Add, I64Add, I32Add));
			case IrOpcode.Sub:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Sub, I64Sub, I32Sub));
			case IrOpcode.Mul:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Mul, I64Mul, I32Mul));
			case IrOpcode.Div:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, F64Div, I64DivS, I32DivS));
			case IrOpcode.Mod:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32RemS, I64RemS, I32RemS));
			case IrOpcode.BitAnd:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32And, I64And, I32And));
			case IrOpcode.BitXor:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32Xor, I64Xor, I32Xor));
			case IrOpcode.BitOr:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, arithmeticInstruction(left.type, I32Or, I64Or, I32Or));
			case IrOpcode.ShiftLeft:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				shift(body, output, left, right, values, arithmeticInstruction(left.type, I32Shl, I64Shl, I32Shl));
			case IrOpcode.ShiftRight:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				shift(body, output, left, right, values, arithmeticInstruction(left.type, I32ShrS, I64ShrS, I32ShrS));
			case IrOpcode.UnsignedShiftRight:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				shift(body, output, left, right, values, arithmeticInstruction(left.type, I32ShrU, I64ShrU, I32ShrU));
			case IrOpcode.Less:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values,
					comparisonInstruction(left.type, F32Lt, F64Lt, I64LtS, I32LtS));
			case IrOpcode.LessEqual:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values,
					comparisonInstruction(left.type, F32Le, F64Le, I64LeS, I32LeS));
			case IrOpcode.UnsignedLess:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64LtU : I32LtU);
			case IrOpcode.UnsignedLessEqual:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64LeU : I32LeU);
			case IrOpcode.UnsignedDiv:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64DivU : I32DivU);
			case IrOpcode.UnsignedMod:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				binary(body, output, left, right, values, left.type.match(I64) ? I64RemU : I32RemU);
			case IrOpcode.Equal:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				var nullEquality = (switch left.type {
					case Dyn:
						true;
					default:
						false;
				}) && (nullValues.exists(left.id) || nullValues.exists(right.id))
					? context.representation.model.nullEquality(requiredLocal(values,
					(nullValues.exists(left.id) ? right : left).id), requiredLocal(values, output.id)) : null;
				if (nullEquality != null) emit(body, nullEquality);
				else emit(body,
					context.representation.values.equal(requiredLocal(values, output.id),
					left,
					right,
					requiredLocal(values, left.id),
					requiredLocal(values, right.id)));
			case IrOpcode.EnumDynamicBox, IrOpcode.EnumDynamicView, IrOpcode.EnumTagBox, IrOpcode.EnumTagUnbox,
				IrOpcode.InlineEnumBox, IrOpcode.InlineEnumUnbox:
				throw new InternalError("Unlowered IR intrinsic reached Wasm");
			case IrOpcode.Call:
				var output = ir.value(ir.output(row)), name = ir.symbol(row), arguments = ir.operandValues(row, 0);
				var model = context.representation.model;
				if (name.name == "__dynamic_equal"
					&& arguments.length == 2
					&& (nullValues.exists(arguments[0].id) || nullValues.exists(arguments[1].id))) {
					var other = nullValues.exists(arguments[0].id) ? arguments[1] : arguments[0],
						nullEquality = model.nullEquality(requiredLocal(values, other.id),
							requiredLocal(values, output.id));
					if (nullEquality != null) {
						emit(body, nullEquality);
						return;
					}
				}
				if (name.name == compiler.ir.names.IrReferenceIdentity.NAME) {
					emit(body, model.referenceIdentity([for (argument in arguments) requiredLocal(values, argument.id)],
						requiredLocal(values, output.id)));
					return;
				}
				if (name.name == compiler.ir.names.IrReceiverCheck.NAME) {
					if (!knownNonNull) emit(body, nullAccessCheck(arguments[0], values));
					return;
				}
				if (compiler.ir.passes.scalars.IrScalarWordBits.matches(name.name)) {
					if (arguments.length != 1 || !compiler.ir.passes.scalars.IrScalarWordBits.valid(name.name,
						arguments[0].type, output.type))
						throw new InternalError("Invalid scalar word transport signature");
					body.push(LocalGet(requiredLocal(values, arguments[0].id)));
					if (!((switch output.type {
						case I32, EnumTag(_):
							true;
						default:
							false;
					}) && (switch arguments[0].type {
						case I32, EnumTag(_):
							true;
						default:
							false;
					}))) body.push(name.name == compiler.ir.passes.scalars.IrScalarWordBits.PACK
						? I64ExtendI32U : I32WrapI64);
					body.push(LocalSet(requiredLocal(values, output.id)));
					return;
				}
				if (name.name == compiler.ir.passes.values.IrValueLaneReference.PACK
					|| name.name == compiler.ir.passes.values.IrValueLaneReference.UNPACK) {
					body.push(LocalGet(requiredLocal(values, arguments[0].id)));
					emit(body, model.referenceLane(name.name == compiler.ir.passes.values.IrValueLaneReference.PACK
						? arguments[0].type : output.type,
						name.name == compiler.ir.passes.values.IrValueLaneReference.UNPACK));
					body.push(LocalSet(requiredLocal(values, output.id)));
					return;
				}
				if (name.name == compiler.backend.wasm.WasmScalarAbi.RETURN_MARKER) {
					for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
					return;
				}
				if (name.name == compiler.backend.wasm.WasmScalarAbi.RETHROW_MARKER) {
					body.push(LocalGet(requiredLocal(values, arguments[1].id)));
					body.push(If(null));
					if (context.runtimeNeutral && context.exceptionState != null) emitNeutralThrow(body,
						requiredLocal(values, arguments[0].id),
						context.exceptionDepth + 1);
					else if (context.exceptionTag == null) body.push(Unreachable);
					else {
						body.push(LocalGet(requiredLocal(values, arguments[0].id)));
						body.push(Throw(context.exceptionTag));
					}
					body.push(End);
					return;
				}
				if (model.hasScalarCall(name.name)) {
					var index = functions.get(name.name);
					if (index == null) throw new InternalError('Missing scalar Wasm function "$name"');
					emit(body, model.scalarCall(name.name, output, arguments, (switch (output.type) {
						case Void:
							true;
						default:
							false;
					}) ? -1 : requiredLocal(values,
						output.id), [for (argument in arguments) requiredLocal(values, argument.id)], index));
					return;
				}
				var host = WasmModuleSupport.hostCNative(context.program, name.name);
				if (host != null) lowerCNativeCall(body, output, host.name, arguments, values, functions);
				else {
					var runtimeName = name.name;
					for (native in context.program.natives) if (native.name == name.name) runtimeName = native.symbol;
					if (runtimeName == "__value_iterator_new") {
						var array = nullCheckable(arguments[0]);
						if (array != null)
							emit(body, nullAccessCheck(array, values));
						lowerIteratorNew(body, output, arguments[0], values, allocator);
						return;
					}
					if (runtimeName == "__value_iterator_array" || runtimeName == "__value_iterator_advance") {
						var iterator = arguments[0],
							iteratorLocal = requiredLocal(values, iterator.id),
							destination = requiredLocal(values,
								output.id);
						var represented = context.representation.model.valueIterator(runtimeName
							== "__value_iterator_advance",
							iterator, destination, iteratorLocal);
						if (emitIfHandled(body, represented)) {} else if (runtimeName == "__value_iterator_array") {
							emit(body, [
								LocalGet(iteratorLocal),
								I32Load(WasmLayout.ITERATOR_ARRAY_OFFSET),
								LocalSet(destination)
							]);
						} else {
							var sequence:Array<WasmInstruction> = [
								LocalGet(iteratorLocal),
								I32Load(WasmLayout.ITERATOR_POSITION_OFFSET),
								LocalGet(iteratorLocal),
								I32Load(WasmLayout.ITERATOR_ARRAY_OFFSET),
								I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
								I32LtS,
								If(null),
								LocalGet(iteratorLocal),
								I32Load(WasmLayout.ITERATOR_POSITION_OFFSET),
								LocalSet(destination),
								LocalGet(iteratorLocal),
								LocalGet(destination),
								I32Const(1),
								I32Add,
								I32Store(WasmLayout.ITERATOR_POSITION_OFFSET),
								Else
							];
							sequence = sequence.concat(trapOrThrow(1));
							sequence.push(End);
							emit(body, sequence);
						}
						return;
					}
					var outputLocal = (switch (output.type) {
						case Void:
							true;
						default:
							false;
					}) ? -1 : requiredLocal(values, output.id), interop = context.representation.interop,
						represented = interop == null ? UseDefault : interop.lowerRuntimeCall(runtimeName,
						output,
						arguments,
						outputLocal,
						[for (argument in arguments) requiredLocal(values, argument.id)]);
					if (emitIfHandled(body, represented)) {} else {
						var fallback =
							context.representation.model.runtimeCallFallback(StringTools.startsWith(name.name,
							"$wasm:closure-receiver:") ? name.name : runtimeName,
							output,
							arguments,
							outputLocal,
							[for (argument in arguments) requiredLocal(values, argument.id)]);
						if (!emitIfHandled(body, fallback)
							&& !lowerInt64Native(body, output, runtimeName, arguments, values)) {
							for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
							var mapParts = WasmModuleSupport.mapNativeParts(name.name),
								projectionIndex:Null<Int> = null;
							if (mapParts != null && (switch (output.type) {
								case Void:
									false;
								default:
									true;
							}) && (mapParts.operation == "keys" || mapParts.operation == "values"))
								projectionIndex = functions.get(WasmGcMaps.projectionName(name.name, output.type));
							body.push(Call(projectionIndex != null
								? projectionIndex : context.representation.model.runtimeFunction(name.name)));
							if ((switch (output.type) {
								case Void:
									false;
								default:
									true;
							})) body.push(LocalSet(requiredLocal(values, output.id)));
						}
					}
				}
			case IrOpcode.CNativeCall:
				lowerCNativeCall(body, ir.value(ir.output(row)), ir.symbol(row).name, ir.operandValues(row, 0), values,
					functions);
		}
	}

	function lowerIteratorNew(body:Array<WasmInstruction>, output:IrValue, array:IrValue, values:Map<Int, Int>,
			allocator:Int):Void {
		var iteratorLocal = requiredLocal(values,
			output.id),
			represented = context.representation.aggregates.iteratorNew(array,
				iteratorLocal,
				requiredLocal(values, array.id));
		if (emitIfHandled(body, represented)) {} else emit(body,
			[
				I32Const(WasmLayout.ITERATOR_SIZE),
				Call(allocator),
				LocalTee(iteratorLocal),
				I32Const(typeId(Abstract("realtime_iterator"))),
				I32Store(0),
				LocalGet(iteratorLocal),
				I32Const(typeId(output.type)),
				I32Store(WasmLayout.ITERATOR_TYPE_OFFSET),
				LocalGet(iteratorLocal),
				LocalGet(requiredLocal(values, array.id)),
				I32Store(WasmLayout.ITERATOR_ARRAY_OFFSET),
				LocalGet(iteratorLocal),
				I32Const(0),
				I32Store(WasmLayout.ITERATOR_POSITION_OFFSET)
			]);
	}

	function lowerCNativeCall(body:Array<WasmInstruction>, output:IrValue, name:String, arguments:Array<IrValue>,
			values:Map<Int, Int>, functions:Map<String, Int>):Void {
		var native:Null<IrCNative> = null;
		for (candidate in context.program.cNatives) if (candidate.name == name) native = candidate;
		if (native == null)
			throw new InternalError('Wasm C native call "$name" has no declared import contract');
		var importIndex = functions.get(name);
		if (importIndex == null)
			throw new InternalError('Wasm C native call "$name" has no declared import contract');
		var pointerLengthImportIndex = -1, pointerReleaseImportIndex = -1;
		if (((switch (native.result) {
			case ManagedBytes:
				true;
			default:
				false;
		}) && native.pointerLength != null)
			|| (WasmModuleSupport.isGcNativePointerType(native.result) && native.pointerOwnership == "owned")) {
			var lengthNative:Null<IrCNative> = null;
			if ((switch (native.result) {
				case ManagedBytes:
					true;
				default:
					false;
			}) && native.pointerLength != null) {
				for (candidate in context.program.cNatives) if (candidate.symbol
					== native.pointerLength) lengthNative = candidate;
				if (lengthNative != null) {
					var importedLength = functions.get(lengthNative.name);
					if (importedLength != null) pointerLengthImportIndex = importedLength;
				}
			}
			if (native.pointerOwnership == "owned" && native.pointerRelease
				!= null) for (candidate in context.program.cNatives) if (candidate.symbol
				== native.pointerRelease) {
				var importedRelease = functions.get(candidate.name);
				if (importedRelease != null) pointerReleaseImportIndex = importedRelease;
			}
		}
		var outputLocal = (switch (output.type) {
			case Void:
				true;
			default:
				false;
		}) ? -1 : requiredLocal(values, output.id), interop = context.representation.interop,
			represented = interop == null ? UseDefault : interop.lowerCNativeCall(native,
			arguments,
			outputLocal,
			[for (argument in arguments) requiredLocal(values, argument.id)],
			importIndex,
			pointerLengthImportIndex,
			pointerReleaseImportIndex);
		if (emitIfHandled(body, represented)) {} else {
			var bytesDataPointer = context.representation.model.runtimeFunction("__haxeon_bytes_data_pointer");
			for (argument in arguments) nativeArgument(body, argument, values, bytesDataPointer);
			body.push(Call(importIndex));
			if ((switch (output.type) {
				case Void:
					false;
				default:
					true;
			})) body.push(LocalSet(requiredLocal(values, output.id)));
		}
	}

	/** Whether `symbol` is an Int64 native the Wasm backends lower inline (`lowerInt64Native`). */
	public static function isInt64Native(symbol:String):Bool
		return switch symbol {
			case "__int64_add", "__int64_and", "__int64_compare", "__int64_div", "__int64_from_float", "__int64_make",
				"__int64_mod", "__int64_mul", "__int64_neg", "__int64_of_int", "__int64_or", "__int64_shl",
				"__int64_shr", "__int64_sub", "__int64_to_int", "__int64_unsigned_compare", "__int64_ushr",
				"__int64_xor": true;
			default: false;
		};

	/** `symbol`, an Int64 native, as Wasm instructions; false when it is not one. */
	static function lowerInt64Native(body:Array<WasmInstruction>,
			output:IrValue,
			symbol:String,
			arguments:Array<IrValue>,
			values:Map<Int, Int>):Bool {
		if (symbol == "__int64_of_int") {
			if (arguments.length != 1 || (switch (arguments[0].type) {
				case I32:
					false;
				default:
					true;
			}) || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.ofInt Wasm native signature");
			body.push(LocalGet(requiredLocal(values, arguments[0].id)));
			body.push(I64ExtendI32S);
			body.push(LocalSet(requiredLocal(values, output.id)));
			return true;
		}
		if (symbol == "__int64_from_float") {
			if (arguments.length != 1 || (switch (arguments[0].type) {
				case F64:
					false;
				default:
					true;
			}) || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.fromFloat Wasm native signature");
			body.push(LocalGet(requiredLocal(values, arguments[0].id)));
			body.push(I64FromF64);
			body.push(LocalSet(requiredLocal(values, output.id)));
			return true;
		}
		if (symbol == "__int64_to_int") {
			if (arguments.length != 1 || (switch (output.type) {
				case I32:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.toInt Wasm native signature");
			body.push(LocalGet(requiredLocal(values, arguments[0].id)));
			body.push(I32WrapI64);
			body.push(LocalSet(requiredLocal(values, output.id)));
			return true;
		}
		// ucompare orders the words as unsigned: only the first test differs.
		if (symbol == "__int64_compare" || symbol == "__int64_unsigned_compare") {
			if (arguments.length != 2 || (switch (output.type) {
				case I32:
					false;
				default:
					true;
			})) throw new InternalError('Invalid $symbol Wasm native signature');
			var outputLocal = requiredLocal(values,
				output.id),
				leftLocal = requiredLocal(values, arguments[0].id),
				rightLocal = requiredLocal(values,
					arguments[1].id);
			body.push(LocalGet(leftLocal));
			body.push(LocalGet(rightLocal));
			body.push(symbol == "__int64_compare" ? I64LtS : I64LtU);
			body.push(If(null));
			body.push(I32Const(-1));
			body.push(LocalSet(outputLocal));
			body.push(Else);
			body.push(LocalGet(leftLocal));
			body.push(LocalGet(rightLocal));
			body.push(I64Eq);
			body.push(If(null));
			body.push(I32Const(0));
			body.push(LocalSet(outputLocal));
			body.push(Else);
			body.push(I32Const(1));
			body.push(LocalSet(outputLocal));
			body.push(End);
			body.push(End);
			return true;
		}
		if (symbol == "__int64_shl" || symbol == "__int64_shr" || symbol == "__int64_ushr") {
			if (arguments.length != 2 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError('Invalid $symbol Wasm native signature');
			var valueLocal = requiredLocal(values,
				arguments[0].id),
				shiftLocal = requiredLocal(values, arguments[1].id),
				outputLocal = requiredLocal(values,
					output.id);
			body.push(LocalGet(shiftLocal));
			body.push(I32Const(0));
			body.push(I32LtS);
			body.push(LocalGet(shiftLocal));
			body.push(I32Const(64));
			body.push(I32LtS);
			body.push(I32Eqz);
			body.push(I32Or);
			body.push(If(null));
			if (symbol == "__int64_shr") {
				body.push(LocalGet(valueLocal));
				body.push(I64Const(0));
				body.push(I64LtS);
				body.push(If(null));
				body.push(I64Const(-1));
				body.push(LocalSet(outputLocal));
				body.push(Else);
				body.push(I64Const(0));
				body.push(LocalSet(outputLocal));
				body.push(End);
			} else {
				body.push(I64Const(0));
				body.push(LocalSet(outputLocal));
			}
			body.push(Else);
			body.push(LocalGet(valueLocal));
			body.push(LocalGet(shiftLocal));
			body.push(I64ExtendI32U);
			body.push(symbol == "__int64_shl" ? I64Shl : symbol == "__int64_shr" ? I64ShrS : I64ShrU);
			body.push(LocalSet(outputLocal));
			body.push(End);
			return true;
		}
		var operation = switch symbol {
			case "__int64_add":
				I64Add;
			case "__int64_sub":
				I64Sub;
			case "__int64_mul":
				I64Mul;
			case "__int64_and":
				I64And;
			case "__int64_or":
				I64Or;
			case "__int64_xor":
				I64Xor;
			case _:
				null;
		};
		// Haxe's truncating division and its remainder. A zero divisor traps, Wasm's division by zero; the minimum divided by -1,
		// which i64.div_s also traps on, is negated instead (wrapping to the minimum), and its remainder is 0.
		if (symbol == "__int64_div" || symbol == "__int64_mod") {
			if (arguments.length != 2 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError('Invalid $symbol Wasm native signature');
			var dividend = requiredLocal(values, arguments[0].id),
				divisor = requiredLocal(values, arguments[1].id),
				result = requiredLocal(values, output.id),
				division = symbol == "__int64_div";
			body.push(LocalGet(divisor));
			body.push(I64Const(-1));
			body.push(I64Eq);
			body.push(If(null));
			if (division) {
				body.push(I64Const(0));
				body.push(LocalGet(dividend));
				body.push(I64Sub);
			} else
				body.push(I64Const(0));
			body.push(LocalSet(result));
			body.push(Else);
			body.push(LocalGet(dividend));
			body.push(LocalGet(divisor));
			body.push(division ? I64DivS : I64RemS);
			body.push(LocalSet(result));
			body.push(End);
			return true;
		}
		if (symbol == "__int64_neg") {
			if (arguments.length != 1 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.neg Wasm native signature");
			body.push(I64Const(0));
			body.push(LocalGet(requiredLocal(values, arguments[0].id)));
			body.push(I64Sub);
			body.push(LocalSet(requiredLocal(values, output.id)));
			return true;
		}
		if (symbol == "__int64_make") {
			if (arguments.length != 2 || (switch (output.type) {
				case I64:
					false;
				default:
					true;
			})) throw new InternalError("Invalid haxe.Int64.make Wasm native signature");
			body.push(LocalGet(requiredLocal(values, arguments[0].id)));
			body.push(I64ExtendI32S);
			body.push(I64Const(32));
			body.push(I64Shl);
			body.push(LocalGet(requiredLocal(values, arguments[1].id)));
			body.push(I64ExtendI32U);
			body.push(I64Or);
			body.push(LocalSet(requiredLocal(values, output.id)));
			return true;
		}
		if (operation == null) return false;
		if (arguments.length != 2 || (switch (output.type) {
			case I64:
				false;
			default:
				true;
		})) throw new InternalError('Invalid $symbol Wasm native signature');
		body.push(LocalGet(requiredLocal(values, arguments[0].id)));
		body.push(LocalGet(requiredLocal(values, arguments[1].id)));
		body.push(operation);
		body.push(LocalSet(requiredLocal(values, output.id)));
		return true;
	}

	static function nativeArgument(body:Array<WasmInstruction>,
			argument:IrValue,
			values:Map<Int, Int>,
			bytesDataPointer:Int):Void {
		body.push(LocalGet(requiredLocal(values, argument.id)));
		switch argument.type {
			case Bytes, ManagedBytes:
				body.push(Call(bytesDataPointer));
			case Abstract("realtime_bytes"):
				body.push(Call(bytesDataPointer));
			case _:
		}
	}

	static function objectField(layout:WasmLayout,
			object:IrValue, fieldName:String):WasmFieldLayout return switch object.type {
				case Obj(name):
					layout.field(name, fieldName);
				default:
					throw new InternalError('Wasm field access requires an object reference, got ${Std.string(object.type)}');
			};

	static function arrayElement(array:IrValue):IrType return switch array.type {
		case Array(element):
			element;
		default:
			throw new InternalError('Wasm array access requires an Array reference, got ${Std.string(array.type)}');
	};

	static function load(type:IrType, offset:Int):WasmInstruction return switch type {
		case I64:
			I64Load(offset);
		case F32:
			F32Load(offset);
		case F64:
			F64Load(offset);
		default:
			I32Load(offset);
	};

	/** Linear Dynamic representation of a value: primitives are boxed with their runtime type id. */
	function boxedValue(type:IrType, source:Int, destination:Int, allocator:Int):Array<WasmInstruction> {
		// A Float32 boxes at its width, its value widened into a Float box's layout (WasmNumberBoxes).
		var widen = type.match(F32), id = typeId(type);
		if (widen)
			type = F64;
		var size = switch type {
			case I32, Bool, RawPtr, TypeRef, Abstract("native_callback"):
				WasmLayout.DYN_I32_SIZE;
			case F64:
				WasmLayout.DYN_F64_SIZE;
			case I64:
				WasmLayout.DYN_I64_SIZE;
			default:
				return [LocalGet(source), LocalSet(destination)];
		};
		var box:Array<WasmInstruction> = [
			I32Const(size),
			Call(allocator),
			LocalTee(destination),
			I32Const(id),
			I32Store(0),
			LocalGet(destination),
			LocalGet(source)
		].concat(widen ? [F64PromoteF32] : []).concat([
			store(type, WasmLayout.DYN_PAYLOAD_OFFSET)
		]);
		return switch type {
			case RawPtr, TypeRef, Abstract("native_callback"):
				[LocalGet(source), I32Eqz, If(null), I32Const(0), LocalSet(destination),
					Else].concat(box).concat([End]);
			default:
				box;
		};
	}

	static function isBoxedPrimitive(type:IrType):Bool return switch type {
		case I32, Bool, I64, F64, RawPtr, TypeRef, Abstract("native_callback"):
			true;
		default:
			false;
	};

	/**
	 * Convert a value between an interface signature and its implementation's: a generic
	 * interface erases type parameters to Dynamic while implementations keep primitives.
	 */
	function adaptInterfaceValue(sourceType:IrType,
			targetType:IrType, source:Int, allocator:Int, dispatchDepth:Int):Array<WasmInstruction> {
		if (compiler.ir.verify.IrVerifier.sameType(sourceType, targetType)) return [LocalGet(source)];
		if (isBoxedPrimitive(sourceType) && (switch (targetType) {
			case Dyn:
				true;
			default:
				false;
		})) {
			var boxed = context.placement.allocate(I32);
			return boxedValue(sourceType, source, boxed, allocator).concat([LocalGet(boxed)]);
		}
		if ((switch (sourceType) {
			case Dyn:
				true;
			default:
				false;
		}) && (switch (targetType) {
			case RawPtr | TypeRef | Abstract("native_callback"):
				true;
			default:
				false;
		})) {
			var pointer = context.placement.allocate(I32);
			return [
				LocalGet(source),
				I32Eqz,
				If(null),
				I32Const(0),
				LocalSet(pointer),
				Else,
				LocalGet(source),
				I32Const(1),
				I32And,
				If(null)
			].concat(trapOrThrow(dispatchDepth + 2)).concat([
				End,
				LocalGet(source),
				I32Load(0),
				I32Const(typeId(targetType)),
				I32Eq,
				I32Eqz,
				If(null)
			]).concat(trapOrThrow(dispatchDepth + 2)).concat([
				End,
				LocalGet(source),
				I32Load(WasmLayout.DYN_PAYLOAD_OFFSET),
				LocalSet(pointer),
				End,
				LocalGet(pointer)
			]);
		}
		if ((switch (sourceType) {
			case Dyn:
				true;
			default:
				false;
		}) && isBoxedPrimitive(targetType)) return [LocalGet(source), load(targetType, WasmLayout.DYN_PAYLOAD_OFFSET)];
		return switch [sourceType, targetType] {
			case [I32, F64]:
				[LocalGet(source), F64ConvertI32S];
			case [F64, I32]:
				[LocalGet(source), I32FromF64];
			default:
				[LocalGet(source)];
		};
	}

	static function store(type:IrType, offset:Int):WasmInstruction return switch type {
		case I64:
			I64Store(offset);
		case F32:
			F32Store(offset);
		case F64:
			F64Store(offset);
		default:
			I32Store(offset);
	};

	static function virtualTargets(program:IrProgram,
			interfaceName:String, methodName:String, functions:Map<String, Int>):Array<{
				typeName:String,
				functionIndex:Int,
				argumentTypes:Array<IrType>,
				resultType:IrType
			}> {
		var result:Array<{typeName:String, functionIndex:Int, argumentTypes:Array<IrType>, resultType:IrType}> = [];
		var index = IrProgramIndex.of(program);
		for (object in index.implementorsOf(interfaceName)) {
			var functionName = index.findMethod(object.name, methodName);
			if (functionName != null) {
				var functionIndex = functions.get(functionName), targetFunction = index.func(functionName);
				if (functionIndex != null) {
					if (targetFunction == null)
						throw new InternalError('Wasm interface target "$functionName" has no Haxe function signature');
					result.push({
						typeName: object.name,
						functionIndex: functionIndex,
						argumentTypes: [for (argument in targetFunction.arguments) argument.type],
						resultType: targetFunction.result
					});
				}
			}
		}
		result.sort((left, right) -> objectInheritanceDepth(program,
			right.typeName) - objectInheritanceDepth(program,
			left.typeName));
		return result;
	}

	static function classVirtualTargets(program:IrProgram,
			staticType:String,
			methodName:String,
			functions:Map<String, Int>):Array<{
				typeName:String,
				functionIndex:Int,
				argumentTypes:Array<IrType>,
				resultType:IrType
			}> {
		var result:Array<{typeName:String, functionIndex:Int, argumentTypes:Array<IrType>, resultType:IrType}> = [];
		var index = IrProgramIndex.of(program);
		for (object in index.subtypesOf(staticType)) {
			var functionName = index.findMethod(object.name, methodName);
			if (functionName != null) {
				var functionIndex = functions.get(functionName), targetFunction = index.func(functionName);
				if (functionIndex != null) {
					if (targetFunction == null)
						throw new InternalError('Wasm class target "$functionName" has no Haxe function signature');
					result.push({
						typeName: object.name,
						functionIndex: functionIndex,
						argumentTypes: [for (argument in targetFunction.arguments) argument.type],
						resultType: targetFunction.result
					});
				}
			}
		}
		result.sort((left, right) -> objectInheritanceDepth(program,
			right.typeName) - objectInheritanceDepth(program,
			left.typeName));
		return result;
	}

	static function isObjectSubtype(program:IrProgram,
			actual:String, expected:String):Bool return IrProgramIndex.of(program).isObjectSubtype(actual,
		expected);

	static function objectInheritanceDepth(program:IrProgram,
			typeName:String):Int return IrProgramIndex.of(program).inheritanceDepth(typeName);

	static function findMethod(program:IrProgram,
			objectName:String, methodName:String):Null<String> return IrProgramIndex.of(program).findMethod(objectName,
		methodName);

	static function implementsInterface(program:IrProgram,
			objectName:String,
			interfaceName:String):Bool return IrProgramIndex.of(program).implementsInterface(objectName,
		interfaceName);

	static function interfaceExtends(program:IrProgram,
			actual:String, expected:String):Bool return IrProgramIndex.of(program).interfaceExtends(actual,
		expected);

	function typeId(type:IrType):Int return context.module.runtimeTypeId(type);

	static function align(value:Int, boundary:Int):Int return (value + boundary - 1) & ~(boundary - 1);

	static function binary(body:Array<WasmInstruction>,
			output:IrValue,
			left:IrValue,
			right:IrValue,
			values:Map<Int, Int>,
			op:WasmInstruction):Void {
		emit(body,
			[
				LocalGet(requiredLocal(values, left.id)),
				LocalGet(requiredLocal(values, right.id)),
				op,
				LocalSet(requiredLocal(values, output.id))
			]);
	}

	static function shift(body:Array<WasmInstruction>,
			output:IrValue,
			left:IrValue,
			right:IrValue,
			values:Map<Int, Int>,
			op:WasmInstruction):Void {
		body.push(LocalGet(requiredLocal(values, left.id)));
		body.push(LocalGet(requiredLocal(values, right.id)));
		if ((switch (left.type) {
			case I64:
				true;
			default:
				false;
		}) && (switch (right.type) {
			case I32:
				true;
			default:
				false;
		})) body.push(I64ExtendI32U);
		body.push(op);
		body.push(LocalSet(requiredLocal(values, output.id)));
	}

	static function arithmeticInstruction(type:IrType,
			f64:WasmInstruction, i64:WasmInstruction, i32:WasmInstruction):WasmInstruction return switch type {
				case F32:
					switch f64 {
						case F64Add: F32Add;
						case F64Sub: F32Sub;
						case F64Mul: F32Mul;
						case F64Div: F32Div;
						default: throw new InternalError('No Float32 form of ${Std.string(f64)}');
					};
				case F64:
					f64;
				case I64:
					i64;
				default:
					i32;
			};

	static function comparisonInstruction(type:IrType, f32:WasmInstruction,
			f64:WasmInstruction, i64:WasmInstruction, i32:WasmInstruction):WasmInstruction return switch type {
				case F32:
					f32;
				case F64:
					f64;
				case I64:
					i64;
				default:
					i32;
			};

	static function rootPrologue(state:WasmFunctionGcRootState, rootLimit:Int):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [
			GlobalGet(state.top),
			I32Const(state.size),
			I32Add,
			I32Const(rootLimit),
			I32LeS,
			I32Eqz,
			If(null),
			Unreachable,
			End,
			GlobalGet(state.top),
			LocalTee(state.frame),
			GlobalGet(state.top),
			I32Store(WasmLayout.ROOT_PREVIOUS_TOP_OFFSET),
			LocalGet(state.frame),
			GlobalGet(state.frameTop),
			I32Store(WasmLayout.ROOT_PREVIOUS_FRAME_OFFSET),
			LocalGet(state.frame),
			I32Const(0),
			I32Store(WasmLayout.ROOT_COUNT_OFFSET),
			LocalGet(state.frame),
			I32Const(state.size),
			I32Add,
			GlobalSet(state.top),
			LocalGet(state.frame),
			GlobalSet(state.frameTop)
		];
		return result;
	}

	function snapshotRoots(body:Array<WasmInstruction>, ?block:Int = -1, ?instruction:Int = -1):Void {
		var rootState = context.gcRootState;
		if (rootState == null || block < 0 || instruction < 0) return;
		var state = rootState;
		var blockLive = state.live.get(block);
		if (blockLive == null) return;
		var live = blockLive.get(instruction);
		if (live == null) return;
		body.push(LocalGet(state.frame));
		body.push(I32Const(live.length));
		body.push(I32Store(WasmLayout.ROOT_COUNT_OFFSET));
		for (denseIndex in 0...live.length) {
			var valueId = live[denseIndex];
			var index = state.slotByValue.get(valueId);
			if (index == null) continue;
			body.push(LocalGet(state.frame));
			body.push(I32Const(WasmLayout.ROOT_VALUES_OFFSET + denseIndex * 4));
			body.push(I32Add);
			body.push(LocalGet(state.slots[index]));
			body.push(I32Store(0));
		}
	}

	function restoreRoots(body:Array<WasmInstruction>):Void {
		var rootState = context.gcRootState;
		if (rootState != null) {
			body.push(LocalGet(rootState.frame));
			body.push(I32Load(WasmLayout.ROOT_PREVIOUS_TOP_OFFSET));
			body.push(GlobalSet(rootState.top));
			body.push(LocalGet(rootState.frame));
			body.push(I32Load(WasmLayout.ROOT_PREVIOUS_FRAME_OFFSET));
			body.push(GlobalSet(rootState.frameTop));
		}
	}

	static function emit(body:Array<WasmInstruction>,
			instructions:Array<WasmInstruction>):Void for (instruction in instructions) body.push(instruction);

	static function emitIfHandled(body:Array<WasmInstruction>, result:WasmLoweringResult):Bool return switch result {
		case Handled(instructions):
			emit(body, instructions);
			true;
		case UseDefault:
			false;
	};

	/**
	 * The number a box holds, as `target` (I32, I64, F64 or F32), through the box reader (`WasmNumberBoxes`): an integer
	 * past the Int64 range converts to a Float as unsigned; a Bool box converts as its Int, a null box reads as zero, and
	 * anything else traps.
	 */
	function dynamicNumber(target:IrType, value:Int, output:Int):Array<WasmInstruction> {
		var placement = context.placement,
			kind = placement.allocate(WasmValueType.I32),
			integer = placement.allocate(WasmValueType.I64),
			number = placement.allocate(WasmValueType.F64);
		// A Float32 reads the number as a Float does, rounded to 32 bits.
		var round:Array<WasmInstruction> = target.match(F32) ? [F32DemoteF64] : [];
		var numeric:Array<WasmInstruction> = switch target {
			case F32 | F64: WasmNumberBoxes.asFloat(kind, integer, number).concat(round);
			case I64: [
				LocalGet(kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(WasmValueType.I64), LocalGet(number),
				I64FromF64,
				Else, LocalGet(integer), End
			];
			default: [
				LocalGet(kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(WasmValueType.I32), LocalGet(number),
				I32FromF64,
				Else, LocalGet(integer), I32WrapI64, End
			];
		};
		var fromBool:Array<WasmInstruction> = switch target {
			case F32 | F64: [F64ConvertI32S].concat(round);
			case I64: [I64ExtendI32S];
			default: [];
		};
		var zero:WasmInstruction = switch target {
			case F32: F32Const(0);
			case F64: F64Const(0);
			case I64: I64Const(0);
			default: I32Const(0);
		};
		return WasmLinearRuntime.readNumberBox(context.module, value, kind, integer, number)
			.concat([LocalGet(kind), If(null)])
			.concat(numeric)
			.concat([
				LocalSet(output), Else, LocalGet(value), I32Eqz, If(null), zero, LocalSet(output), Else,
				LocalGet(value),
				I32Load(0), I32Const(typeId(Bool)), I32Eq, If(null), LocalGet(value),
				load(Bool, WasmLayout.DYN_PAYLOAD_OFFSET)
			])
			.concat(fromBool)
			.concat([LocalSet(output), Else, Unreachable, End, End, End]);
	}
}
