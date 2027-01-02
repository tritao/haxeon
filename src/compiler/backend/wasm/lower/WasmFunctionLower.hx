package compiler.backend.wasm.lower;

import compiler.ir.IrBodyGraph;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrSymbol;
import compiler.ir.IrOpcode;
import compiler.ir.IrBody;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.Ir.IrCNative;
import compiler.ir.IrFunction;
import compiler.ir.IrSwitch;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.linear.WasmGcRoots;
import compiler.backend.wasm.linear.WasmGcRoots.WasmSafepoint;
import compiler.backend.wasm.linear.WasmLinearSafepointAudit;
import compiler.backend.wasm.WasmLayout.WasmFieldLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.lower.WasmFunctionLowerContext.WasmFunctionExceptionState;
import compiler.backend.wasm.lower.WasmFunctionLowerContext.WasmFunctionGcRootState;
import compiler.backend.wasm.runtime.WasmRootFrame.WasmRootStore;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.linear.WasmLinearArrays;
import compiler.backend.wasm.linear.WasmLinearRuntime;
import compiler.backend.wasm.linear.WasmLinearWriteBarrier;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.backend.wasm.runtime.WasmRootFrame;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import runtime.ValueText;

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
	public final functions:SymbolMap<Int>;
	public final values:Map<Int, Int>;
	public final layout:WasmLayout;
	public final allocator:Int;
	public final globals:SymbolMap<Int>;
	public final closureTypes:Map<Int, WasmClosureTypes>;
	public final frames:Array<StructureFrame> = [];
	public final phiBlocks:Map<Int, Bool> = [];

	/**
	 * With Wasm exceptions, the caught value's type: a handler's `block` then yields it, so a `catch` or a throw enters the
	 * handler by branching with the value, and the rewrite to `try_table` catches straight to that block.
	 */
	public var handlerPayload:Null<WasmValueType> = null;

	public function new(structurer:WasmStructurer,
			functions:SymbolMap<Int>,
			values:Map<Int, Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:SymbolMap<Int>,
			closureTypes:Map<Int, WasmClosureTypes>) {
		this.structurer = structurer;
		this.functions = functions;
		this.values = values;
		this.layout = layout;
		this.allocator = allocator;
		this.globals = globals;
		this.closureTypes = closureTypes;
	}

	/** The branch depth, counted from the innermost open frame, of the nearest frame matching `matches`. */
	public function depthOf(matches:(StructureFrame) -> Bool):Int {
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
	final nonNull:compiler.ir.IrPassScratch.IrValueMarks;

	/** The class or record an object type names, for `dereferencedValue`. */
	final objectNamed:(String) -> Null<compiler.ir.Ir.IrObject>;
	final exactTypes:compiler.ir.analysis.IrExactTypeFacts;
	final nullValues:Map<Int, Bool> = [];
	final typeValues:Map<Int, IrType> = [];
	final constArrays:Map<Int, {element:IrType, length:Int, bytes:std.bytes.Bytes}> = [];
	final skippedConstArrayRows:Map<Int, Bool> = [];

	function new(context:WasmFunctionLowerContext) {
		this.context = context;
		ir = context.body;
		var resolution = compiler.ir.analysis.IrMethodResolution.ofProgram(context.program),
			receiverClass = compiler.ir.analysis.IrNonNullFacts.receiverClass(ir),
			graph = new IrBodyGraph().reset(ir);
		objectNamed = resolution.object;
		var nonNullFields = compiler.ir.analysis.IrNonNullFields.of(context.program);
		nonNull = compiler.ir.analysis.IrNonNullFacts.analyzeBody(ir, graph,
			new compiler.ir.IrPassScratch.IrNonNullScratch(),
			receiverClass != null
			&& compiler.ir.analysis.IrNonNullFacts.isMethodReceiver(ir, resolution.object(receiverClass)),
			nonNullFields.fieldsOfId, nonNullFields.argumentsOf(ir.name),
			nonNullFields.returnsNonNullId, nonNullFields.isNonNullGlobalId);
		exactTypes = new compiler.ir.analysis.IrExactTypeFacts().reset(ir, graph);
		for (block in 0...ir.blockCount()) {
			var row = ir.firstRow(block);
			while (row >= 0) {
				var opcode = ir.opcode(row);
				if (opcode == IrOpcode.ConstNull)
					nullValues.set(ir.output(row), true);
				else if (opcode == IrOpcode.TypeValue)
					typeValues.set(ir.output(row), ir.typeOperand(row));
				row = ir.nextRow(row);
			}
		}
		if (!context.runtimeNeutral)
			detectConstantPrimitiveArrays();
	}

	static function isConstDataElement(element:IrType):Bool
		return switch element {
			case I8 | U8 | I16 | U16 | I32 | U32 | Bool | I64 | U64 | F32 | F64: true;
			default: false;
		};

	static function isPureConstOpcode(opcode:IrOpcode):Bool
		return opcode == IrOpcode.ConstInt || opcode == IrOpcode.ConstBool || opcode == IrOpcode.ConstInt64
			|| opcode == IrOpcode.ConstFloat;

	function isConstForElement(element:IrType, valRow:Int):Bool
		return switch element {
			case I8 | U8 | I16 | U16 | I32 | U32: ir.opcode(valRow) == IrOpcode.ConstInt;
			case Bool: ir.opcode(valRow) == IrOpcode.ConstBool || ir.opcode(valRow) == IrOpcode.ConstInt;
			case I64 | U64: ir.opcode(valRow) == IrOpcode.ConstInt64 || ir.opcode(valRow) == IrOpcode.ConstInt;
			case F32 | F64: ir.opcode(valRow) == IrOpcode.ConstFloat;
			default: false;
		};

	function writeConstElement(bytes:std.bytes.Bytes, element:IrType, index:Int, valRow:Int):Void {
		var stride = WasmLayout.arrayStride(element), off = index * stride;
		switch element {
			case I8 | U8:
				bytes.set(off, ir.aux(valRow) & 0xFF);
			case I16 | U16:
				var v = ir.aux(valRow);
				bytes.set(off, v & 0xFF);
				bytes.set(off + 1, (v >> 8) & 0xFF);
			case I32 | U32:
				bytes.setInt32(off, ir.aux(valRow));
			case Bool:
				bytes.setInt32(off, ir.aux(valRow) != 0 ? 1 : 0);
			case I64 | U64:
				if (ir.opcode(valRow) == IrOpcode.ConstInt64) {
					bytes.setInt32(off, ir.auxInt(valRow, 1));
					bytes.setInt32(off + 4, ir.auxInt(valRow, 0));
				} else {
					var v = ir.aux(valRow);
					bytes.setInt32(off, v);
					bytes.setInt32(off + 4, v < 0 ? -1 : 0);
				}
			case F32:
				bytes.setFloat(off, ir.float(valRow));
			case F64:
				bytes.setDouble(off, ir.float(valRow));
			default:
		}
	}

	/**
	 * Detects fixed-length primitive array allocations (`IrOpcode.NewArray`) immediately initialized by constant
	 * `ArraySet` writes in the same block, packing their bytes for passive Wasm data initialization (`array.new_data`
	 * on Wasm GC, `memory.init` on linear32).
	 */
	function detectConstantPrimitiveArrays():Void {
		var foundAny = false;
		for (block in 0...ir.blockCount()) {
			var terminator = ir.terminatorRow(block), row = ir.firstRow(block);
			while (row >= 0 && row != terminator) {
				if (ir.opcode(row) == IrOpcode.NewArray) {
					var arrId = ir.output(row);
					switch ir.valueType(arrId) {
						case Array(elem) if (isConstDataElement(elem)):
							var lenRow = ir.definingRow(ir.operand(row, 0));
							if (lenRow >= 0 && ir.opcode(lenRow) == IrOpcode.ConstInt) {
								var length = ir.aux(lenRow);
								if (length >= 4) {
									var writes:Array<{row:Int, index:Int, valRow:Int}> = [],
										seen:Map<Int, Bool> = [],
										distinct = 0,
										scan = ir.nextRow(row);
									while (scan >= 0 && scan != terminator) {
										var op = ir.opcode(scan);
										if (op == IrOpcode.ArraySet && ir.operand(scan, 0) == arrId) {
											var idxRow = ir.definingRow(ir.operand(scan, 1)),
												valRow = ir.definingRow(ir.operand(scan, 2));
											if (idxRow < 0 || ir.opcode(idxRow) != IrOpcode.ConstInt || valRow < 0)
												break;
											var idx = ir.aux(idxRow);
											if (idx < 0 || idx >= length || !isConstForElement(elem, valRow))
												break;
											if (!seen.exists(idx)) {
												seen.set(idx, true);
												distinct++;
											}
											writes.push({row: scan, index: idx, valRow: valRow});
											scan = ir.nextRow(scan);
										} else if (isPureConstOpcode(op)) {
											scan = ir.nextRow(scan);
										} else {
											break;
										}
									}
									if (distinct >= 4 && distinct * 2 >= length) {
										var stride = WasmLayout.arrayStride(elem),
											bytes = std.bytes.Bytes.alloc(length * stride);
										for (w in writes) {
											writeConstElement(bytes, elem, w.index, w.valRow);
											skippedConstArrayRows.set(w.row, true);
										}
										constArrays.set(row, {element: elem, length: length, bytes: bytes});
										foundAny = true;
									}
								}
							}
						default:
					}
				}
				row = ir.nextRow(row);
			}
		}
		if (!foundAny)
			return;
		// Skip pure constant definitions whose values were only consumed by the folded ArraySets/alloc length.
		var used:Map<Int, Bool> = [];
		for (block in 0...ir.blockCount()) {
			var row = ir.firstRow(block);
			while (row >= 0) {
				if (!skippedConstArrayRows.exists(row) && !constArrays.exists(row))
					for (i in 0...ir.operandCount(row))
						used.set(ir.operand(row, i), true);
				row = ir.nextRow(row);
			}
		}
		for (i in 0...ir.bindingCount())
			if (!ir.isInlineBinding(i))
				used.set(ir.bindingValue(i), true);
		for (block in 0...ir.blockCount()) {
			var terminator = ir.terminatorRow(block), row = ir.firstRow(block);
			while (row >= 0 && row != terminator) {
				if (isPureConstOpcode(ir.opcode(row)) && !used.exists(ir.output(row)))
					skippedConstArrayRows.set(row, true);
				row = ir.nextRow(row);
			}
		}
	}

	static function requiredLocal(locals:Map<Int, Int>, valueId:Int):Int {
		var local = locals.get(valueId);
		if (local == null) throw new InternalError('Unknown Wasm local for value $valueId');
		return local;
	}

	public static function lower(module:WasmModule,
			fn:IrFunction,
			functions:SymbolMap<Int>,
			type:WasmFunctionType,
			layout:WasmLayout,
			allocator:Int,
			rootTop:Int,
			rootLimit:Int,
			globals:SymbolMap<Int>,
			strings:Map<String, Int>,
			closureTypes:Map<Int, WasmClosureTypes>,
			tableSlots:Map<String, Int>,
			exceptionTag:Null<Int>,
			rootPoints:Array<WasmSafepoint>,
			program:IrProgram,
			representation:WasmRepresentationSet,
			staticDataAddresses:Map<String, Int>,
			runtimeNeutral:Bool = false,
			hasHaxeExceptions:Bool = false,
			?pendingExceptionFlag:Int,
			?pendingExceptionValue:Int,
			?safepoints:WasmLinearSafepointAudit):WasmFunction {
		var context = new WasmFunctionLowerContext(module,
			fn,
			program,
			representation,
			strings,
			tableSlots,
			staticDataAddresses,
			exceptionTag,
			rootPoints,
			runtimeNeutral,
			hasHaxeExceptions,
			pendingExceptionFlag,
			pendingExceptionValue);
		context.safepoints = safepoints;
		return new WasmFunctionLower(context).lowerFunction(functions,
			type,
			layout,
			allocator,
			rootTop,
			rootLimit,
			globals,
			closureTypes);
	}

	function lowerFunction(functions:SymbolMap<Int>,
			type:WasmFunctionType,
			layout:WasmLayout,
			allocator:Int,
			rootTop:Int,
			rootLimit:Int,
			globals:SymbolMap<Int>,
			closureTypes:Map<Int, WasmClosureTypes>):WasmFunction {
		var fn = context.irFunction,
			graph = new IrBodyGraph().reset(ir, true),
			placement = context.placement,
			valueLocals = context.valueLocals,
			locals = context.locals;
		var rootIds:Map<Int, Bool> = [],
			live:Map<Int, Map<Int, Array<Int>>> = [],
			scalarRoots:Map<Int, Array<Int>> = [],
			synthetic = -1;
		var scalarRefLocals = context.representation.model.scalarReferenceLocals();
		var scalarOwners = [for (owner in scalarRefLocals.keys()) owner];
		scalarOwners.sort((left, right) -> left - right);
		for (owner in scalarOwners) {
			var locals = scalarRefLocals.get(owner);
			if (locals == null)
				continue;
			var ids:Array<Int> = [];
			for (local in locals) {
				var id = synthetic--;
				valueLocals.set(id, local);
				ids.push(id);
			}
			scalarRoots.set(owner, ids);
		}
		// A scalar place roots each of its reference locals, under a synthetic id.
		function roots(values:Array<Int>):Array<Int> {
			var references:Array<Int> = [];
			for (valueId in values) {
				var ids = scalarRoots.get(valueId);
				if (ids != null) for (id in ids) references.push(id);
				else references.push(valueId);
			}
			for (valueId in references)
				rootIds.set(valueId, true);
			return references;
		}
		for (point in context.rootPoints) {
			var blockLive = live.get(point.block);
			if (blockLive == null) {
				blockLive = [];
				live.set(point.block, blockLive);
			}
			blockLive.set(point.instruction, roots(point.liveReferences));
			var rows = context.safepointRows.get(point.block);
			if (rows == null)
				context.safepointRows.set(point.block, rows = []);
			rows.set(point.instruction, true);
		}
		var failing:Map<Int, Map<Int, Array<Int>>> = [];
		if (context.safepoints != null && graph.hasTry)
			for (block => rows in WasmGcRoots.liveBeforeRows(ir)) {
				var underHandler:Map<Int, Array<Int>> = [];
				for (instruction => references in rows)
					underHandler.set(instruction, roots(references));
				failing.set(block, underHandler);
			}
		var rootValueIds = [for (valueId in rootIds.keys()) valueId];
		rootValueIds.sort((left, right) -> left - right);
		var rootLocals:Map<Int, Int> = [for (valueId in rootValueIds) valueId => requiredLocal(valueLocals, valueId)];
		if (rootValueIds.length == 0)
			context.gcRootState = null;
		else {
			var plan = new WasmRootFrame(ir, graph, live, failing, rootValueIds);
			context.gcRootState = {
				frame: placement.allocate(I32),
				top: rootTop,
				locals: rootLocals,
				plan: plan,
				size: align(WasmLayout.ROOT_VALUES_OFFSET + plan.slotCount * 4, 8)
			};
		}
		var structurer = new WasmStructurer(ir.name, graph);
		// In the neutral profile every function in an exception-enabled module handles exceptions: a callee can return a
		// pending exception to a caller that owns the active Haxe handler.
		context.exceptionState = ((context.exceptionTag != null && graph.hasTry)
			|| (context.runtimeNeutral && context.hasHaxeExceptions)) ? {
				exception: placement.allocate(context.representation.values.valueType(Dyn)),
				tag: context.exceptionTag
			} : null;
		var body = lowerStructured(structurer,
			functions,
			valueLocals,
			layout,
			allocator,
			globals,
			closureTypes);
		var rootState = context.gcRootState;
		if (rootState != null) {
			var rooted:Array<WasmInstruction> = rootPrologue(rootState, rootLimit);
			rooted = rooted.concat(body);
			var exceptionTag = context.exceptionTag;
			if (exceptionTag != null && !context.runtimeNeutral) {
				var exceptionLocal = placement.allocate(context.representation.values.valueType(Dyn)),
					protectedBody:Array<WasmInstruction> = [Try(null)];
				protectedBody = protectedBody.concat(rooted);
				protectedBody = protectedBody.concat([Catch(exceptionTag), LocalSet(exceptionLocal)]);
				restoreRoots(protectedBody);
				protectedBody = protectedBody.concat([
					LocalGet(exceptionLocal),
					Throw(exceptionTag),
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
		if (wrapped != null) {
			// What the wrapper adds around the body belongs to no row, so it must not allocate.
			var audit = context.safepoints;
			if (audit != null)
				audit.requireNone(wrapped, body, 'the exception wrapper of ${ir.name}');
			body = wrapped;
		}
		return new WasmFunction(fn.name, type, locals, body);
	}

	function lowerStructured(structurer:WasmStructurer,
			functions:SymbolMap<Int>,
			values:Map<Int, Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:SymbolMap<Int>,
			closureTypes:Map<Int, WasmClosureTypes>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [],
			state = new StructuredEmission(structurer,
				functions,
				values,
				layout,
				allocator,
				globals,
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
		// Neutral profile: an exception no handler here catches leaves this block for the pending return after it.
		var exceptionState = context.exceptionState,
			pending = context.runtimeNeutral && exceptionState != null;
		if (exceptionState != null && !pending)
			state.handlerPayload = context.representation.values.valueType(Dyn);
		if (pending) {
			body.push(Block(null));
			state.frames.push(PendingExceptionFrame);
		}
		structuredTree(body, state, ir.blockId(0));
		body.push(Unreachable);
		if (pending && exceptionState != null) {
			body.push(End);
			emitPendingReturn(body, exceptionState);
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
					body.push(Block(state.structurer.graph.isHandler(last) ? state.handlerPayload : null));
					state.frames.push(BlockFrame(last));
					pending.push(Tree(last));
					pending.push(Close);
					pending.push(Within(blockId, children, count - 1));
				} else {
					var block = state.structurer.graph.indexOf(blockId),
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
				var rootState = context.gcRootState,
					rootStores = rootState == null ? null : rootState.plan.storesOnEdge(source,
						target);
				if (rootState != null && rootStores != null)
					for (store in rootStores)
						emit(body, rootStore(rootState, store));
				if (state.phiBlocks.exists(target)) emitEdgeCopies(body, source,
					state.structurer.graph.indexOf(target), state.values);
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
						&& state.structurer.graph.isHandler(followedBy)):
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
			handler = exceptions == null ? -1 : state.structurer.graph.handlerAtEntry(id),
			neutral = context.runtimeNeutral && exceptions != null,
			tag = exceptions != null && !neutral ? exceptions.tag : null,
			covered:Array<WasmInstruction> = [];
		function flush():Void {
			var catchTag = tag;
			if (handler >= 0 && catchTag != null && raises(covered)) {
				body.push(Try(null));
				emit(body, covered);
				emit(body, [
					Catch(catchTag),
					Br(state.exceptionDepth(handler) + 1),
					End
				]);
			} else
				emit(body, covered);
			covered = [];
		}
		if (neutral)
			context.exceptionDepth = state.exceptionDepth(handler);
		var audit = context.safepoints;
		// Holds row `index`'s calls, from `start` in `covered`, against the safepoints the root analysis recorded.
		function checkRow(start:Int, index:Int, opcode:IrOpcode):Void {
			var checker = audit;
			if (checker == null)
				return;
			var rootState = context.gcRootState,
				points = context.safepointRows.get(id),
				safepoint = points != null && points.exists(index),
				failureRoots:Null<Array<WasmInstruction>> = null;
			if (!safepoint && handler >= 0 && rootState != null) {
				var stores = rootState.plan.failureStores(id, index);
				if (stores != null)
					failureRoots = [for (store in stores) for (instruction in rootStore(rootState, store)) instruction];
			}
			checker.row(covered, start, safepoint, failureRoots,
				'${ir.name} block $id instruction $index, ${opcode.name()}');
		}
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
						0) : state.structurer.graph.outerHandler(ir.auxInt(row, 0));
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
					if (skippedConstArrayRows.exists(row)) {
						row = ir.nextRow(row);
						index++;
						continue;
					}
					var constArray = constArrays.get(row);
					if (constArray != null) {
						context.module.data.push({
							offset: 0,
							bytes: constArray.bytes,
							passive: true,
							censusCategory: "const arrays"
						});
						var dataIndex = context.module.data.length - 1,
							destination = requiredLocal(state.values, ir.output(row));
						switch context.representation.aggregates.arrayFromData(constArray.element, constArray.length,
							dataIndex, destination) {
							case Handled(instructions):
								emit(covered, instructions);
							case UseDefault:
								var allocName = ir.opcode(row) == IrOpcode.NewArray
									? "__array_alloc_" + compiler.ir.IrArrayNatives.kindOf(constArray.element)
									: ir.symbol(row).name;
								var allocFn = state.functions.get(IrSymbol.of(allocName).symbolId());
								if (allocFn == null)
									throw new InternalError('Missing linear array allocator $allocName');
								emit(covered, [
									I32Const(constArray.length),
									Call(allocFn),
									LocalTee(destination),
									I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
									I32Const(0),
									I32Const(constArray.bytes.length),
									MemoryInit(dataIndex)
								]);
						}
						checkRow(start, index, ir.opcode(row));
						row = ir.nextRow(row);
						index++;
						continue;
					}
					lowerInstruction(covered, block, row, state.values, state.functions, state.layout, state.allocator,
						state.globals, state.closureTypes, nonNull.has(row));
					checkRow(start, index, ir.opcode(row));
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

	/**
	 * The load of a `MemoryLoad` or `SpanGet` element of type `type`, whose size and signedness are packed in `aux`
	 * (size << 1 | signed), from the address on the stack.
	 */
	static function memoryLoad(type:IrType, aux:Int):WasmInstruction {
		var size = aux >> 1, signed = aux & 1 != 0;
		return switch type {
			case F32: F32Load(0);
			case F64: F64Load(0);
			case I64: I64Load(0);
			default: switch size {
					case 1: signed ? I32Load8S(0) : I32Load8U(0);
					case 2: signed ? I32Load16S(0) : I32Load16U(0);
					case 4: I32Load(0);
					default: throw new InternalError('Unsupported Wasm raw memory load size $size');
				};
		};
	}

	/**
	 * Fails a runtime check with `failure`: calls `std.RuntimeError.raise` (ADR 0033), which throws, or traps in a module that
	 * cannot throw. In a runtime-neutral module the call leaves the exception pending, and the function leaves for its handler.
	 */
	function trapOrThrow(failure:WasmRuntimeFailure, extraIfs:Int = 0):Array<WasmInstruction>
		return failWith(context.representation.values.raiseFailure(failure), extraIfs);

	/** `trapOrThrow` with the call of `raise` given: null traps. */
	function failWith(raise:Null<Array<WasmInstruction>>, extraIfs:Int):Array<WasmInstruction> {
		if (raise == null)
			return [Unreachable];
		if (!context.runtimeNeutral)
			return raise.concat([Unreachable]);
		if (context.exceptionState == null)
			return [Unreachable];
		return raise.concat([Br(context.exceptionDepth + extraIfs)]);
	}

	/**
	 * The value `instruction` reads through, which Haxe checks for null before it reads, as HashLink does: a null value throws a
	 * catchable exception instead of reading address zero (wasm32) or trapping (Wasm GC). A method call and a receiver check
	 * check their receiver themselves. A value class instance is never null, and a scalar call's result fields are locals.
	 */
	function dereferencedValue(row:Int):Null<IrValue> {
		var value:Null<IrValue> = switch ir.opcode(row) {
			case IrOpcode.FieldGet if (ir.symbol(row).name != compiler.ir.IrSymbol.CHECK_FIELD
				&& !ir.symbol(row).name.startsWith(WasmScalarAbi.RESULT_FIELD_PREFIX)):
				ir.value(ir.operand(row, 0));
			case IrOpcode.FieldSet, IrOpcode.InstanceClosure, IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.ArraySize,
				IrOpcode.SpanGet, IrOpcode.IteratorNew, IrOpcode.EnumField:
				ir.value(ir.operand(row, 0));
			case IrOpcode.EnumIndex:
				ir.valueType(ir.operand(row, 0)).match(EnumTag(_)) ? null : ir.value(ir.operand(row, 0));
			case IrOpcode.Call if (ir.operandCount(row) > 0
				&& ir.symbol(row).hasFlag(compiler.ir.IrSymbol.FLAG_READS_ARRAY)):
				ir.value(ir.operand(row, 0));
			default: null;
		};
		return value == null ? null : nullCheckable(value);
	}

	/** `value`, or null when it cannot be null: a value object is never null. */
	function nullCheckable(value:IrValue):Null<IrValue>
		return switch value.type {
			case Obj(nameSym): var name = nameSym.name();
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
		].concat(trapOrThrow(NullAccess, 1)).concat([End]);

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
			blockId:Int,
			row:Int,
			values:Map<Int, Int>,
			functions:SymbolMap<Int>,
			layout:WasmLayout,
			allocator:Int,
			globals:SymbolMap<Int>,
			closureTypes:Map<Int, WasmClosureTypes>,
			knownNonNull:Bool = false):Void {
		var scalar = context.representation.model.scalarLocal(ir, row, values);
		if (scalar != null) {
			emit(body, scalar);
			return;
		}
		var isNonNull = knownNonNull == true;
		var dereferenced = isNonNull ? null : dereferencedValue(row);
		if (dereferenced != null)
			emit(body, nullAccessCheck(dereferenced, values));
		var exceptionState = context.exceptionState;
		switch ir.opcode(row) {
			case IrOpcode.Phi:
			case IrOpcode.Unreachable, IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Jump,
				IrOpcode.Branch,
				IrOpcode.Switch:
				throw new InternalError('A terminator is lowered with its block, not as an instruction');
			case IrOpcode.ClassId:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body, context.representation.values.classId(value, requiredLocal(values, output.id),
					requiredLocal(values, value.id)));
			case IrOpcode.ExactTypeTest:
				var output = ir.value(ir.output(row));
				emit(body, context.representation.model.exactTypeTest(requiredLocal(values, ir.operand(row, 0)),
					requiredLocal(values, ir.operand(row, 1)), requiredLocal(values, output.id)));
			case IrOpcode.NullCheck:
				if (!isNonNull)
					emit(body, nullAccessCheck(ir.value(ir.operand(row, 0)), values));
			case IrOpcode.ExactCast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body, context.representation.values.exactCast(output, requiredLocal(values, output.id),
					requiredLocal(values, value.id)));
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
				var output = ir.value(ir.output(row)), pointer = ir.value(ir.operand(row, 0));
				emit(body, [
					LocalGet(requiredLocal(values, pointer.id)),
					memoryLoad(output.type, ir.aux(row)),
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.SpanGet:
				// HashLink's `vspan` read: one unsigned compare of the index with `length` (which also rejects a negative
				// index), then a load from `base` at the index times the element's size.
				var output = ir.value(ir.output(row)),
					span = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1)),
					spanLocal = requiredLocal(values, span.id),
					indexLocal = requiredLocal(values, index.id),
					base = context.placement.allocate(WasmValueType.I32),
					length = context.placement.allocate(WasmValueType.I32);
				var read = context.representation.aggregates.fieldGet(span, "base", base, spanLocal)
					.concat(context.representation.aggregates.fieldGet(span, "length", length, spanLocal))
					.concat([
						LocalGet(indexLocal),
						LocalGet(length),
						I32LtU,
						If(null),
						LocalGet(base),
						LocalGet(indexLocal),
						I32Const(ir.aux(row) >> 1),
						I32Mul,
						I32Add,
						memoryLoad(output.type, ir.aux(row)),
						LocalSet(requiredLocal(values, output.id)),
						Else
					])
					.concat(trapOrThrow(IndexOutOfBounds, 1));
				read.push(End);
				emit(body, read);
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				throw new InternalError("A structure access reached Wasm unexpanded (IrStructureAccess)");
			case IrOpcode.MemoryStore:
				var pointer = ir.value(ir.operand(row, 0)), value = ir.value(ir.operand(row, 1)), size = ir.aux(row);
				var store:Array<WasmInstruction> = switch value.type {
					case F32:
						[F32Store(0)];
					case F64:
						[F64Store(0)];
					case I64:
						[I64ScalarStore(0)];
					default:
						switch size {
							case 1:
								[I32Store8(0)];
							case 2:
								[I32Store16(0)];
							case 4:
								[WasmLinearWriteBarrier.store(value.type, 0)];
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
			case IrOpcode.ConstInt64:
				var output = ir.value(ir.output(row));
				emit(body, [
					I64Const(std.Int64.make(ir.auxInt(row, 0), ir.auxInt(row, 1))),
					LocalSet(requiredLocal(values, output.id))
				]);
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
				var provenExact = switch output.type {
					case Obj(nameSym): var name = nameSym.name();
						var obj = objectNamed(name);
						(obj == null || !obj.isValue)
							&& (ir.aux(row) == compiler.ir.IrBuilder.PROVEN_CAST
							|| exactTypes.exactType(blockId, value.id) == name
							|| exactTypes.isInstance(blockId, value.id, name));
					default: false;
				};
				if (provenExact)
					emit(body, context.representation.values.exactCast(output, requiredLocal(values, output.id),
						requiredLocal(values, value.id)));
				else {
					var represented = context.representation.values.safeCast(output,
						value,
						requiredLocal(values, output.id),
						requiredLocal(values, value.id));
					var closureCastName = output.type.match(Function(_, _))
						? context.representation.model.closureCastName(output.type) : null;
					if (emitIfHandled(body, represented)) {} else if (closureCastName != null) {
						var castId = SymbolTable.known(closureCastName),
							castIndex = castId.isNone() ? null : functions.get(castId);
						if (castIndex == null)
							throw new InternalError('Missing reachable Wasm32 closure cast helper for ${compiler.ir.IrTypeIdentity.text(output.type)}');
						// A closure created with another representation is adapted (WasmLinearClosureAdapters).
						emit(body,
							[
								LocalGet(requiredLocal(values, value.id)),
								Call(castIndex),
								LocalSet(requiredLocal(values, output.id))
							]);
					} else switch output.type {
						case I32, F64 if ((switch (value.type) {
							case Dyn:
								true;
							default:
								false;
						})):
						// Any boxed number converts to Int or Float, as on HashLink: JSON gives an Int box for a whole number.
						emit(body,
							dynamicNumber(output.type, requiredLocal(values, value.id),
							requiredLocal(values, output.id)));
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
						})): emit(
							body,
							// Null reads as false, as HashLink's hl_dyn_casti does; a box of another type fails the cast (ADR 0033).
							[
								LocalGet(requiredLocal(values, value.id)),
								I32Eqz,
								If(null),
								I32Const(0),
								LocalSet(requiredLocal(values, output.id)),
								Else,
								LocalGet(requiredLocal(values, value.id)),
								I32Load(0),
								I32Const(typeId(output.type)),
								I32Eq,
								If(null),
								LocalGet(requiredLocal(values, value.id)),
								load(output.type, WasmLayout.DYN_PAYLOAD_OFFSET),
								LocalSet(requiredLocal(values, output.id)),
								Else
							].concat(trapOrThrow(InvalidCast, 2)).concat([
								End,
								End
							])
						);
						case _ if (isHandleScalar(output.type) && (switch (value.type) {
							case Dyn:
								true;
							default:
								false;
						})): var source = requiredLocal(values, value.id),
							destination = requiredLocal(values, output.id);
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
							].concat(trapOrThrow(InvalidCast, 2)).concat([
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
							]).concat(trapOrThrow(InvalidCast, 2)).concat([
								End,
								End
							]));
						case Array(_) | Iterator(_) | ManagedBytes if (value.type.match(Dyn)):
							// The IR checked the other references before the cast (`IrCheckedDynamicCasts`), and leaves these to the target.
							emit(body,
								checkedReference(output.type, requiredLocal(values, value.id),
								requiredLocal(values, output.id)));
						default:
							emit(body, [
								LocalGet(requiredLocal(values, value.id)),
								LocalSet(requiredLocal(values, output.id))
							]);
					}
				}
			case IrOpcode.BeginTry, IrOpcode.EndTry:
				throw new InternalError('A try region is laid out by the structured lowering, not lowered as an instruction');
			case IrOpcode.Catch:
				var output = ir.value(ir.output(row));
				if (exceptionState == null)
					throw new InternalError('Wasm exception lowering has no active exception state');
				emit(body, [LocalGet(exceptionState.exception), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.GlobalGet:
				var output = ir.value(ir.output(row)), sym = ir.symbol(row);
				var global = globals.get(sym.symbolId());
				if (global == null) throw new InternalError('Wasm global "${sym.name}" is not declared');
				emit(body, [GlobalGet(global), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.TypeDescriptor:
				var output = ir.value(ir.output(row)), declaration = ir.symbol(row).name;
				var name = compiler.ir.passes.objects.IrTypeDescriptors.global(declaration),
					globalId = SymbolTable.known(name),
					global = globalId.isNone() ? null : globals.get(globalId);
				if (global == null) throw new InternalError('Wasm global "$name" is not declared');
				emit(body, [GlobalGet(global), LocalSet(requiredLocal(values, output.id))]);
			case IrOpcode.GlobalSet:
				var sym = ir.symbol(row), value = ir.value(ir.operand(row, 0));
				var global = globals.get(sym.symbolId());
				if (global == null) throw new InternalError('Wasm global "${sym.name}" is not declared');
				emit(body, [LocalGet(requiredLocal(values, value.id)), GlobalSet(global)]);
			case IrOpcode.StaticClosure:
				var output = ir.value(ir.output(row)), name = ir.symbol(row);
				var functionIndex = functions.get(name.symbolId());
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
				var typeInfo = closureTypes.get(IrTypeIds.id(closure.type));
				if (typeInfo == null)
					throw new InternalError('Wasm closure type ${compiler.ir.IrTypeIdentity.text(closure.type)} has no indirect signature');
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
				var functionIndex = functions.get(name.symbolId());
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
				if (!isNonNull) emit(body, nullAccessCheck(object, values));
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
					case Obj(objectNameSym): var objectName = objectNameSym.name();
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
								functionIndex:Null<Int> = null;
							if (functionName != null) {
								var functionId = SymbolTable.known(functionName);
								if (!functionId.isNone())
									functionIndex = functions.get(functionId);
							}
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
										I32Const(typeId(Obj(SymbolTable.intern(target.typeName)))),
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
					default:
						// An interface call is a call of its dispatch entry (IrInterfaceDispatch), so no receiver here is an interface value.
						throw new InternalError('Wasm method call requires an object receiver, not ${compiler.ir.IrTypeIdentity.text(object.type)} (.$methodName)');
				}
			case IrOpcode.ConstString:
				var output = ir.value(ir.output(row)), value = ir.string(row);
				var represented = context.representation.values.constantString(value,
					requiredLocal(values, output.id), context.strings);
				if (emitIfHandled(body, represented)) {} else {
					var pointer = context.strings.get(value);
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
					var cache:Null<Int> = null;
					if (arguments.length == 0) {
						var cacheKey = WasmModuleSupport.enumCaseKey(typeName, constructor),
							cacheId = SymbolTable.known(cacheKey);
						cache = cacheId.isNone() ? null : globals.get(cacheId);
						if (cache == null)
							throw new InternalError('Missing Wasm global "$cacheKey"');
					}
					if (cache != null) {
						emit(body, [GlobalGet(cache), LocalTee(requiredLocal(values, output.id)), I32Eqz, If(null)]);
					}
					emit(body,
						[
							I32Const(enumLayout.size),
							Call(allocator),
							LocalTee(requiredLocal(values, output.id)),
							I32Const(typeId(Enum(SymbolTable.intern(typeName)))),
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
								WasmLinearWriteBarrier.store(argument.type, 0)
							]);
						offset += WasmLayout.sizeOf(argument.type);
					}
					if (cache != null) emit(body, [LocalGet(requiredLocal(values, output.id)), GlobalSet(cache), End]);
				}
			case IrOpcode.EnumIndex if (ir.valueType(ir.operand(row, 0)).match(EnumTag(_))):
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				emit(body,
					[LocalGet(requiredLocal(values, value.id)), I32Eqz,
					If(null)].concat(trapOrThrow(NullAccess, 1)).concat([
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
						case Enum(nameSym): var name = nameSym.name();
							name;
						default:
							throw new InternalError('Wasm enum field access requires an enum value, got ${compiler.ir.IrTypeIdentity.text(value.type)}');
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
			case IrOpcode.Select:
				var output = ir.value(ir.output(row));
				var cond = ir.operand(row, 0);
				var whenTrue = ir.operand(row, 1);
				var whenFalse = ir.operand(row, 2);
				var wasmType = context.representation.values.valueType(output.type);
				var selectOp:WasmInstruction = switch wasmType {
					case I32 | I64 | F32 | F64: Select;
					default: SelectTyped(wasmType);
				};
				emit(body, [
					LocalGet(requiredLocal(values, whenTrue)),
					LocalGet(requiredLocal(values, whenFalse)),
					LocalGet(requiredLocal(values, cond)),
					selectOp,
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.FloatUnary:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				var op:IrOpcode.IrFloatUnaryOp = ir.aux(row);
				var instr:WasmInstruction = if (output.type.match(F32)) {
					switch op {
						case Sqrt: F32Sqrt;
						case Abs: F32Abs;
						case Floor: F32Floor;
						case Ceil: F32Ceil;
						case Trunc: F32Trunc;
						case Nearest: F32Nearest;
						default: throw new InternalError('Unsupported FloatUnary op ${ir.aux(row)}');
					}
				} else {
					switch op {
						case Sqrt: F64Sqrt;
						case Abs: F64Abs;
						case Floor: F64Floor;
						case Ceil: F64Ceil;
						case Trunc: F64Trunc;
						case Nearest: F64Nearest;
						default: throw new InternalError('Unsupported FloatUnary op ${ir.aux(row)}');
					}
				};
				emit(body, [
					LocalGet(requiredLocal(values, value.id)),
					instr,
					LocalSet(requiredLocal(values, output.id))
				]);
			case IrOpcode.RefEqual:
				var output = ir.value(ir.output(row)),
					left = ir.value(ir.operand(row, 0)),
					right = ir.value(ir.operand(row, 1));
				emit(body,
					context.representation.model.referenceIdentity([
						requiredLocal(values, left.id),
						requiredLocal(values, right.id)
					], requiredLocal(values, output.id)));
			case IrOpcode.BitCast:
				var output = ir.value(ir.output(row)), value = ir.value(ir.operand(row, 0));
				if (!compiler.ir.IrVerifier.isValidBitCast(value.type, output.type))
					throw new InternalError('Invalid BitCast from ${value.type} to ${output.type}');
				body.push(LocalGet(requiredLocal(values, value.id)));
				switch [value.type, output.type] {
					case [EnumTag(_), I32] | [I32, EnumTag(_)]:
					case [F32, I32]: body.push(I32ReinterpretF32);
					case [I32, F32]: body.push(F32ReinterpretI32);
					case [F64, I64]: body.push(I64ReinterpretF64);
					case [I64, F64]: body.push(F64ReinterpretI64);
					default:
						body.push(output.type.match(I64) ? I64ExtendI32U : I32WrapI64);
				}
				body.push(LocalSet(requiredLocal(values, output.id)));
			case IrOpcode.StringLength:
				var output = ir.value(ir.output(row)), source = ir.value(ir.operand(row, 0));
				emit(body,
					context.representation.model.stringLength(requiredLocal(values, source.id),
					requiredLocal(values, output.id)));
			case IrOpcode.StringByteAt:
				var output = ir.value(ir.output(row)),
					source = ir.value(ir.operand(row, 0)),
					index = ir.value(ir.operand(row, 1));
				emit(body,
					context.representation.model.stringByteAt(requiredLocal(values, source.id),
					requiredLocal(values, index.id), requiredLocal(values, output.id),
					compiler.ir.passes.arrays.IrBoundsCheckElimination.unchecked(ir.aux(row))));
			case IrOpcode.NewObject:
				var output = ir.value(ir.output(row)), typeName = ir.symbol(row).name;
				emit(body, context.representation.aggregates.newObject(typeName, requiredLocal(values, output.id)));
			case IrOpcode.NewArray:
				var output = ir.value(ir.output(row)),
					length = ir.value(ir.operand(row, 0)),
					element = switch output.type {
						case Array(e): e;
						default: throw new InternalError("NewArray requires an array type");
					},
						destLocal = requiredLocal(values, output.id),
						lenLocal = requiredLocal(values, length.id);
				var represented = context.representation.aggregates.newArray(element, lenLocal, destLocal);
				if (emitIfHandled(body, represented)) {} else {
					var allocName = "__array_alloc_" + compiler.ir.IrArrayNatives.kindOf(element);
					var allocFn = functions.get(IrSymbol.of(allocName).symbolId());
					if (allocFn == null)
						throw new InternalError('Missing linear array allocator $allocName');
					emit(body, [LocalGet(lenLocal), Call(allocFn), LocalSet(destLocal)]);
				}
			case IrOpcode.ValueInit:
				var output = ir.value(ir.output(row));
				emit(body,
					context.representation.aggregates
					.newObject(compiler.ir.IrTypeTools.valueObjectName(output.type),
					requiredLocal(values, output.id)));
			case IrOpcode.FieldGet if (ir.symbol(row).name == compiler.ir.IrSymbol.CHECK_FIELD):
				var output = ir.value(ir.output(row)), object = ir.value(ir.operand(row, 0));
				var check:Array<WasmInstruction> = [
					LocalGet(requiredLocal(values, object.id)),
					context.representation.model.nullTest(object.type),
					If(null)
				];
				check = check.concat(trapOrThrow(NullAccess, 1)).concat([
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
					requiredLocal(values, index.id), IrBoundsCheckElimination.unchecked(ir.aux(row)));
				if (emitIfHandled(body, represented)) {} else {
					var element = arrayElement(array), stride = WasmLayout.arrayStride(element);
					if (IrBoundsCheckElimination.unchecked(ir.aux(row))) {
						emit(body, [
							LocalGet(requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
							LocalGet(requiredLocal(values, index.id)),
							I32Const(stride),
							I32Mul,
							I32Add,
							WasmLinearArrays.arrayLoad(element, 0),
							LocalSet(requiredLocal(values, output.id))
						]);
					} else {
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
						arrayBody = arrayBody.concat(trapOrThrow(IndexOutOfBounds, 1));
						arrayBody.push(End);
						emit(body, arrayBody);
					}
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
					requiredLocal(values, value.id), IrBoundsCheckElimination.unchecked(ir.aux(row)));
				if (emitIfHandled(body, represented)) {} else {
					var element = arrayElement(array), stride = WasmLayout.arrayStride(element);
					if (IrBoundsCheckElimination.unchecked(ir.aux(row))) {
						emit(body, [
							LocalGet(requiredLocal(values, array.id)),
							I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
							LocalGet(requiredLocal(values, index.id)),
							I32Const(stride),
							I32Mul,
							I32Add,
							LocalGet(requiredLocal(values, value.id)),
							WasmLinearArrays.arrayStore(element, 0)
						]);
					} else {
						// As a read: one unsigned compare also rejects a negative index, and a write never lengthens the array (ADR 0031).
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
							Else
						];
						arrayBody = arrayBody.concat(trapOrThrow(IndexOutOfBounds, 1));
						arrayBody.push(End);
						emit(body, arrayBody);
					}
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
					iteratorBody = iteratorBody.concat(trapOrThrow(NullAccess, 1));
					iteratorBody = iteratorBody.concat([
						Else,
						LocalGet(iteratorLocal),
						I32Load(arrayOffset),
						I32Eqz,
						If(null)
					]);
					iteratorBody = iteratorBody.concat(trapOrThrow(NullAccess, 2));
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
					var readAny = ((switch (output.type) {
						case Dyn, Structure(_):
							true;
						default:
							false;
					}) && WasmModuleSupport.declaresNative(context.program, "__array_get_any"))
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
					iteratorBody = iteratorBody.concat(trapOrThrow(IteratorExhausted, 3));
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
				var nullEquality = ((switch left.type {
					case Dyn:
						true;
					default:
						false;
				}) && (nullValues.exists(left.id) || nullValues.exists(right.id)))
					? context.representation.model.nullEquality(requiredLocal(values,
					(nullValues.exists(left.id) ? right : left).id), requiredLocal(values, output.id)) : null;
				if (nullEquality != null) emit(body, nullEquality);
				else emit(body,
					context.representation.values.equal(requiredLocal(values, output.id),
					left,
					right,
					requiredLocal(values, left.id),
					requiredLocal(values, right.id)));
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
				var intrinsic = name.intrinsic();
				if (name.name == compiler.ir.IrRuntimeFailure.NAME) {
					// A check the IR makes itself fails as the runtime's own checks do (ADR 0033), with its kind and message.
					var raise = context.representation.values.raiseFunction();
					emit(body, failWith(raise == null ? null : [
						LocalGet(requiredLocal(values, arguments[0].id)),
						LocalGet(requiredLocal(values, arguments[1].id)),
						Call(raise)
					], 0));
					return;
				}
				if (name.name == compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID) {
					emit(body,
						model.objectClassId(requiredLocal(values, arguments[0].id), requiredLocal(values, output.id)));
					return;
				}
				if (intrinsic == compiler.ir.IrIntrinsic.LaneReferencePack
					|| intrinsic == compiler.ir.IrIntrinsic.LaneReferenceUnpack) {
					var unpack = intrinsic == compiler.ir.IrIntrinsic.LaneReferenceUnpack;
					body.push(LocalGet(requiredLocal(values, arguments[0].id)));
					emit(body, model.referenceLane(unpack ? output.type : arguments[0].type, unpack));
					body.push(LocalSet(requiredLocal(values, output.id)));
					return;
				}
				if (name.intrinsic() == compiler.ir.IrIntrinsic.WasmScalarReturn) {
					for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
					return;
				}
				if (name.intrinsic() == compiler.ir.IrIntrinsic.WasmScalarRethrow) {
					body.push(LocalGet(requiredLocal(values, arguments[1].id)));
					body.push(If(null));
					if (context.runtimeNeutral && context.exceptionState != null) emitNeutralThrow(body,
						requiredLocal(values, arguments[0].id),
						context.exceptionDepth + 1);
					else {
						var tag = context.exceptionTag;
						if (tag == null) body.push(Unreachable);
						else {
							body.push(LocalGet(requiredLocal(values, arguments[0].id)));
							body.push(Throw(tag));
						}
					}
					body.push(End);
					return;
				}
				if (model.hasScalarCall(name.name)) {
					var index = functions.get(name.symbolId());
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
							sequence = sequence.concat(trapOrThrow(IteratorExhausted, 1));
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
					if (emitIfHandled(body, represented)) {} else if (runtimeName == "__std_is_exact_type"
						&& arguments.length == 2
						&& outputLocal >= 0
						&& (switch typeValues.get(arguments[1].id) {
							case Obj(_): true;
							default: false;
						})) {
						emit(body, context.representation.model.exactTypeTest(requiredLocal(values, arguments[0].id),
							requiredLocal(values, arguments[1].id), outputLocal));
					} else {
						var fallback =
							context.representation.model.runtimeCallFallback(runtimeName
							== compiler.ir.passes.scalars.IrScalarClosures.RECEIVER_QUERY ? name.name : runtimeName,
							output,
							arguments,
							outputLocal,
							[for (argument in arguments) requiredLocal(values, argument.id)]);
						if (!emitIfHandled(body, fallback)
							&& !lowerInt64Native(body, output, runtimeName, arguments, values)) {
							for (argument in arguments) body.push(LocalGet(requiredLocal(values, argument.id)));
							body.push(Call(context.representation.model.runtimeFunction(name.name)));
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
				I32Const(typeId(Abstract(compiler.ir.IrTypeTools.HX_ITERATOR))),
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
			values:Map<Int, Int>, functions:SymbolMap<Int>):Void {
		var native:Null<IrCNative> = null;
		for (candidate in context.program.cNatives) if (candidate.name == name) native = candidate;
		if (native == null)
			throw new InternalError('Wasm C native call "$name" has no declared import contract');
		var importId = SymbolTable.known(name),
			importIndex = importId.isNone() ? null : functions.get(importId);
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
					var lengthId = SymbolTable.known(lengthNative.name),
						importedLength = lengthId.isNone() ? null : functions.get(lengthId);
					if (importedLength != null) pointerLengthImportIndex = importedLength;
				}
			}
			if (native.pointerOwnership == "owned" && native.pointerRelease
				!= null) for (candidate in context.program.cNatives) if (candidate.symbol
				== native.pointerRelease) {
				var releaseId = SymbolTable.known(candidate.name),
					importedRelease = releaseId.isNone() ? null : functions.get(releaseId);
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
				"__int64_shr", "__int64_sub", "__int64_unsigned_compare", "__int64_ushr",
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
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES):
				body.push(Call(bytesDataPointer));
			case _:
		}
	}

	static function objectField(layout:WasmLayout,
			object:IrValue, fieldName:String):WasmFieldLayout return switch object.type {
				case Obj(nameSym): var name = nameSym.name();
					layout.field(name, fieldName);
				default:
					throw new InternalError('Wasm field access requires an object reference, got ${compiler.ir.IrTypeIdentity.text(object.type)}');
			};

	static function arrayElement(array:IrValue):IrType return switch array.type {
		case Array(element):
			element;
		default:
			throw new InternalError('Wasm array access requires an Array reference, got ${compiler.ir.IrTypeIdentity.text(array.type)}');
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
		var size = compiler.backend.wasm.WasmTarget.linearBoxSize(type);
		if (size == 0)
			return [LocalGet(source), LocalSet(destination)];
		// A Float32 boxes at its width, its value widened into a Float box's layout (WasmNumberBoxes).
		var widen = type.match(F32), id = typeId(type);
		if (widen)
			type = F64;
		var box:Array<WasmInstruction> = [
			I32Const(size),
			Call(allocator),
			LocalTee(destination),
			I32Const(id),
			I32Store(0),
			LocalGet(destination),
			LocalGet(source)
		].concat(widen ? [F64PromoteF32] : []).concat([
			WasmLinearWriteBarrier.store(type, WasmLayout.DYN_PAYLOAD_OFFSET)
		]);
		return isHandleScalar(type)
			? [LocalGet(source), I32Eqz, If(null), I32Const(0), LocalSet(destination), Else].concat(box).concat([End])
			: box;
	}

	/**
	 * Copies the Dynamic in `source` to `destination` as an array, an iterator or bytes. Every such value has one header whatever
	 * its element type is, and a value with another throws, as on HashLink and Wasm GC, instead of being read as one; null passes.
	 */
	function checkedReference(type:IrType, source:Int, destination:Int):Array<WasmInstruction> {
		var header:IrType = switch type {
			case Array(_): Array(Dyn);
			case Iterator(_): Abstract(compiler.ir.IrTypeTools.HX_ITERATOR);
			default: type;
		};
		return [
			LocalGet(source),
			If(null),
			// A static closure is a tagged address, with no header to read.
			LocalGet(source),
			I32Const(1),
			I32And,
			If(null)
		].concat(trapOrThrow(InvalidCast, 2)).concat([
			End,
			LocalGet(source),
			I32Load(0),
			I32Const(typeId(header)),
			I32Eq,
			I32Eqz,
			If(null)
		]).concat(trapOrThrow(InvalidCast, 2)).concat([
			End,
			End,
			LocalGet(source),
			LocalSet(destination)
		]);
	}

	static inline function isHandleScalar(type:IrType):Bool
		return switch type {
			case RawPtr, TypeRef: true;
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): true;
			default: false;
		};

	static function isBoxedPrimitive(type:IrType):Bool return switch type {
		case I32, Bool, I64, F64, RawPtr, TypeRef:
			true;
		case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK):
			true;
		default:
			false;
	};

	static function classVirtualTargets(program:IrProgram,
			staticType:String,
			methodName:String,
			functions:SymbolMap<Int>):Array<{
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
				var functionId = SymbolTable.known(functionName),
					functionIndex = functionId.isNone() ? null : functions.get(functionId),
					targetFunction = index.func(functionName);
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
						default: throw new InternalError('No Float32 form of ${ValueText.of(f64)}');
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
		// The count covers no slot until a safepoint has written them all (WasmRootFrame).
		return [
			I32Const(rootLimit - state.size),
			GlobalGet(state.top),
			I32LtS,
			If(null),
			Unreachable,
			End,
			GlobalGet(state.top),
			LocalTee(state.frame),
			// The frame's size and a count of 0, in one store.
			I64Const(std.Int64.ofInt(state.size)),
			I64Store(WasmLayout.ROOT_FRAME_SIZE_OFFSET),
			LocalGet(state.frame),
			I32Const(state.size),
			I32Add,
			GlobalSet(state.top)
		];
	}

	static inline function rootSlotOffset(slot:Int):Int
		return WasmLayout.ROOT_VALUES_OFFSET + slot * 4;

	static function rootStore(state:WasmFunctionGcRootState, store:WasmRootStore):Array<WasmInstruction>
		return store.slot == WasmRootFrame.COUNT ? [
			LocalGet(state.frame),
			I32Const(state.plan.slotCount),
			I32Store(WasmLayout.ROOT_COUNT_OFFSET)
		] : [
			LocalGet(state.frame),
			store.value == WasmRootFrame.NONE ? I32Const(0) : LocalGet(requiredLocal(state.locals, store.value)),
			I32Store(rootSlotOffset(store.slot))
		];

	function snapshotRoots(body:Array<WasmInstruction>, block:Int = -1, instruction:Int = -1):Void {
		var rootState = context.gcRootState,
			blockIndex = block ?? -1,
			instructionIndex = instruction ?? -1;
		if (rootState == null || blockIndex < 0 || instructionIndex < 0) return;
		var stores = rootState.plan.storesAt(blockIndex, instructionIndex);
		if (stores != null)
			for (store in stores)
				emit(body, rootStore(rootState, store));
	}

	function restoreRoots(body:Array<WasmInstruction>):Void {
		var rootState = context.gcRootState;
		if (rootState != null) {
			// The frame starts where the root stack ended before it.
			body.push(LocalGet(rootState.frame));
			body.push(GlobalSet(rootState.top));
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
	 * anything else fails the cast (ADR 0033), as on HashLink.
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
			.concat([LocalSet(output), Else])
			.concat(trapOrThrow(InvalidCast, 3))
			.concat([End, End, End]);
	}
}
