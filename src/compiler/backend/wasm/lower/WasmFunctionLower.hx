package compiler.backend.wasm.lower;

import compiler.ir.IrBodyGraph;
import compiler.ir.IrTypeIds;
import compiler.ir.IrSymbol;
import compiler.ir.IrOpcode;
import compiler.ir.IrBody;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrFunction;
import compiler.ir.IrSwitch;
import compiler.backend.wasm.WasmModuleSupport.WasmClosureTypes;
import compiler.backend.wasm.linear.WasmGcRoots;
import compiler.backend.wasm.linear.WasmGcRoots.WasmSafepoint;
import compiler.backend.wasm.linear.WasmLinearSafepointAudit;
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
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.runtime.WasmRootFrame;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.backend.wasm.runtime.WasmScalarAbi;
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

@:allow(compiler.backend.wasm.lower)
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
					WasmInstructionLower.lowerInstruction(this, covered, block, row, state.values, state.functions,
						state.layout, state.allocator,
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

	/** Whether `symbol` is an Int64 native the Wasm backends lower inline (`WasmCallLower.lowerInt64Native`). */
	public static function isInt64Native(symbol:String):Bool
		return WasmCallLower.isInt64Native(symbol);

	function typeId(type:IrType):Int return context.module.runtimeTypeId(type);

	static function align(value:Int, boundary:Int):Int return (value + boundary - 1) & ~(boundary - 1);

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
}
