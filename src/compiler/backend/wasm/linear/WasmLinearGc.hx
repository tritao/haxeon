package compiler.backend.wasm.linear;

import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrTypeTools;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.runtime.RuntimeType;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;

class WasmLinearGc {
	static inline final TRACE_LEAF = 1;
	static inline final TRACE_NATIVE_LAYOUT = 2;

	/** Places the static GC trace tables (dense class table + sorted sparse table + deduplicated offset lists). */
	public static function placeTraceTable(module:WasmModule, program:IrProgram, layout:WasmLayout, start:Int,
			?liveObjects:Map<String, Bool>, ?liveEnums:Map<String, Bool>):{
				denseAddress:Int,
				denseCount:Int,
				sparseAddress:Int,
				sparseCount:Int,
				hasNativeLayout:Bool,
				hasEnumDescriptors:Bool,
				end:Int
			} {
		var plan = module.runtimeTypeIds,
			denseCount = plan == null ? 0 : plan.classHashes.length;
		var offsetLists:Array<Array<Int>> = [],
			offsetListIndex:Map<String, Int> = [];
		function internOffsets(offsets:Array<Int>):Int {
			for (off in offsets)
				if (off < 0 || off > 0xffff)
					throw new InternalError('GC trace field offset out of u16 range: $off');
			var key = offsets.join(","),
				existing = offsetListIndex.get(key);
			if (existing != null)
				return existing;
			var idx = offsetLists.length;
			offsetListIndex.set(key, idx);
			offsetLists.push(offsets);
			return idx;
		}

		// Descriptor placeholders before final addresses are known:
		//   kind 0 = leaf (TRACE_LEAF), 1 = nativeLayout (TRACE_NATIVE_LAYOUT),
		//   2 = offset list (index into offsetLists), 3 = enum ctor table (index into enumTables).
		var enumTables:Array<Array<Int>> = [];
		var denseEntries:Array<{kind:Int, index:Int}> = [for (_ in 0...denseCount) {kind: -1, index: 0}];
		var sparseEntries:Array<{id:Int, kind:Int, index:Int}> = [];
		var seenSparse:Map<Int, Bool> = [];
		function record(id:Int, kind:Int, index:Int):Void {
			var classIndex = id - WasmTypeIdPlan.CLASS_BASE;
			if (classIndex >= 0 && classIndex < denseCount)
				denseEntries[classIndex] = {kind: kind, index: index};
			else if (!seenSparse.exists(id)) {
				seenSparse.set(id, true);
				sparseEntries.push({id: id, kind: kind, index: index});
			}
		}

		var leafTypes:Array<IrType> = [I32, Bool, I64, F64, RawPtr, TypeRef, Abstract(IrTypeTools.NATIVE_CALLBACK)];
		for (leaf in leafTypes)
			record(module.runtimeTypeId(leaf), 0, 0);

		var hasNativeLayout = false;
		for (object in program.objects) {
			if (liveObjects != null && !liveObjects.exists(object.name))
				continue;
			var id = module.runtimeTypeId(Obj(SymbolTable.intern(object.name)));
			if (object.nativeLayout != null) {
				hasNativeLayout = true;
				record(id, 1, 0);
			} else {
				var offsets:Array<Int> = [];
				for (field in layout.object(object.name).fields)
					if (WasmTarget.isReference(IrTypeTools.valueType(field.type)))
						offsets.push(field.offset);
				if (offsets.length == 0)
					record(id, 0, 0);
				else
					record(id, 2, internOffsets(offsets));
			}
		}

		for (enumDecl in program.enums) {
			if (liveEnums != null && !liveEnums.exists(enumDecl.name))
				continue;
			var id = module.runtimeTypeId(Enum(SymbolTable.intern(enumDecl.name))),
				enumLayout = layout.enumType(enumDecl.name),
				caseLists:Array<Int> = [],
				anyRefs = false;
			for (caseIndex in 0...enumLayout.cases.length) {
				var offsets:Array<Int> = [];
				for (fieldIndex in 0...enumLayout.cases[caseIndex].length) {
					var field = layout.enumField(enumDecl.name, caseIndex, fieldIndex);
					if (WasmTarget.isReference(IrTypeTools.valueType(field.type)))
						offsets.push(field.offset);
				}
				if (offsets.length == 0)
					caseLists.push(-1);
				else {
					anyRefs = true;
					caseLists.push(internOffsets(offsets));
				}
			}
			if (!anyRefs)
				record(id, 0, 0);
			else {
				var tableIndex = enumTables.length;
				enumTables.push(caseLists);
				record(id, 3, tableIndex);
			}
		}

		var walks = false;
		for (native in program.natives)
			if (RuntimeType.walkOperation(native.symbol) != null)
				walks = true;
		if (walks)
			record(module.runtimeTypeId(WasmLinearWalkRecords.MAP_WALK_TYPE), 2,
				internOffsets([WasmLayout.MAP_WALK_NEXT_OFFSET, WasmLayout.MAP_WALK_DROPS_OFFSET]));
		record(module.runtimeTypeId(Abstract(IrTypeTools.HX_ITERATOR)), 2,
			internOffsets([WasmLayout.ITERATOR_ARRAY_OFFSET]));
		record(WasmLayout.CLOSURE_TYPE_ID, 2, internOffsets([WasmLayout.CLOSURE_RECEIVER_OFFSET]));

		sparseEntries.sort((a, b) -> a.id < b.id ? -1 : (a.id > b.id ? 1 : 0));

		var address = WasmModuleSupport.align(start, 4);
		var denseOffset = 0,
			cursor = denseCount * 4;
		var sparseOffset = cursor;
		cursor += sparseEntries.length * 8;
		var listAddresses:Array<Int> = [];
		for (offsets in offsetLists) {
			cursor = WasmModuleSupport.align(cursor, 4);
			listAddresses.push(address + cursor);
			cursor += 2 + offsets.length * 2;
		}
		var enumTableAddresses:Array<Int> = [];
		for (caseLists in enumTables) {
			cursor = WasmModuleSupport.align(cursor, 4);
			enumTableAddresses.push(address + cursor);
			cursor += 4 + caseLists.length * 4;
		}
		var totalSize = WasmModuleSupport.align(cursor, 4);
		if (totalSize == 0)
			return {
				denseAddress: 0,
				denseCount: 0,
				sparseAddress: 0,
				sparseCount: 0,
				hasNativeLayout: false,
				hasEnumDescriptors: false,
				end: start
			};

		var bytes = std.bytes.Bytes.alloc(totalSize);
		function encodeDesc(kind:Int, index:Int):Int
			return switch kind {
				case 0: TRACE_LEAF;
				case 1: TRACE_NATIVE_LAYOUT;
				case 2: listAddresses[index];
				case 3: enumTableAddresses[index] | 1;
				default: 0;
			};

		for (i in 0...denseCount) {
			var entry = denseEntries[i];
			if (entry.kind >= 0)
				bytes.setInt32(denseOffset + i * 4, encodeDesc(entry.kind, entry.index));
		}
		for (i in 0...sparseEntries.length) {
			var entry = sparseEntries[i],
				at = sparseOffset + i * 8;
			bytes.setInt32(at, entry.id);
			bytes.setInt32(at + 4, encodeDesc(entry.kind, entry.index));
		}
		for (i in 0...offsetLists.length) {
			var offsets = offsetLists[i],
				at = listAddresses[i] - address,
				count = offsets.length;
			bytes.set(at, count & 0xff);
			bytes.set(at + 1, (count >> 8) & 0xff);
			for (j in 0...count) {
				var off = offsets[j],
					pos = at + 2 + j * 2;
				bytes.set(pos, off & 0xff);
				bytes.set(pos + 1, (off >> 8) & 0xff);
			}
		}
		for (i in 0...enumTables.length) {
			var caseLists = enumTables[i],
				at = enumTableAddresses[i] - address;
			bytes.setInt32(at, caseLists.length);
			for (j in 0...caseLists.length) {
				var listIdx = caseLists[j];
				bytes.setInt32(at + 4 + j * 4, listIdx < 0 ? 0 : listAddresses[listIdx]);
			}
		}
		module.data.push({offset: address, bytes: bytes, censusCategory: "gc trace table"});
		return {
			denseAddress: denseCount > 0 ? address + denseOffset : 0,
			denseCount: denseCount,
			sparseAddress: sparseEntries.length > 0 ? address + sparseOffset : 0,
			sparseCount: sparseEntries.length,
			hasNativeLayout: hasNativeLayout,
			hasEnumDescriptors: enumTables.length > 0,
			end: address + totalSize
		};
	}

	/** Defines the collector, whose index the builder reserves so the linked C allocator can call it. */
	public static function build(context:WasmLinearContext):Void {
		context.markFunction = addGcMark(context);
		context.traceFunction = addGcTrace(context);
		defineGcCollector(context);
	}

	/** Pushes the top of the heap, which the C runtime keeps in its state. */
	static function loadHeapTop(builder:WasmFunctionBuilder, context:WasmLinearContext):Void {
		builder.i32Const(context.heapState);
		builder.emit(I32Load(WasmLayout.HEAP_STATE_HEAP_TOP));
	}

	/** Wraps the runtime functions at `positions` among the module's defined functions. */
	public static function wrapRuntimeFunctions(context:WasmLinearContext, positions:Array<Int>):Void {
		var module = context.module;
		for (index in positions) {
			var fn = module.functions[index];
			// The collector's own functions and the allocator hold no references; linked C functions are not rewritten.
			if (fn.name == "__haxeon_gc_mark" || fn.name == "__haxeon_gc_trace" || fn.name == "__haxeon_gc_collect"
				|| fn.name == "__haxeon_alloc"
				|| fn.encodedBody != null)
				continue;
			module.setFunction(module.imports.length + index, wrapRuntimeFunction(context, fn));
		}
	}

	static function wrapRuntimeFunction(context:WasmLinearContext, fn:WasmFunction):WasmFunction {
		var rootTop = context.rootTop,
			rootLimit = context.rootLimit,
			exceptionTag = context.exceptionTag,
			runtimeNeutral = context.options.wasmRuntimeNeutral == true;
		// A collection only starts inside a call, so the frame has to be current at each call that can return to
		// code reading locals. Tail calls (`Call; Return`) read no caller locals afterwards, so they need no root
		// snapshot; a helper with only tail calls needs no shadow frame at all.
		var nonTailCalls:Array<Int> = [];
		for (index in 0...fn.body.length)
			if (mayCollectOrThrow(context, fn.body[index]) && !isTailCall(fn.body, index))
				nonTailCalls.push(index);
		var makesAnyCalls = nonTailCalls.length > 0;
		if (!makesAnyCalls) {
			for (instruction in fn.body)
				if (mayCollectOrThrow(context, instruction)) {
					makesAnyCalls = true;
					break;
				}
		}
		if (!makesAnyCalls || (nonTailCalls.length == 0 && !runtimeNeutral))
			return fn;
		var rootSlots:Array<Int> = [];
		if (nonTailCalls.length > 0) {
			var liveAcrossCall = localsLiveAcrossNonTailCalls(fn.body, nonTailCalls);
			for (index in 0...fn.type.parameters.length)
				if ((switch (fn.type.parameters[index]) {
					case I32: true;
					default: false;
				}) && liveAcrossCall.exists(index))
					rootSlots.push(index);
			for (index in 0...fn.locals.length)
				if ((switch (fn.locals[index].type) {
					case I32: true;
					default: false;
				}) && liveAcrossCall.exists(fn.type.parameters.length + index))
					rootSlots.push(fn.type.parameters.length + index);
		}
		if (rootSlots.length == 0 && !runtimeNeutral)
			return fn;
		var frame:Null<Int> = null,
			locals = fn.locals.copy(),
			functionFrame = fn.type.parameters.length + locals.length,
			exceptionLocal = functionFrame + 1;
		if (rootSlots.length > 0) {
			frame = functionFrame;
			locals.push({type: I32});
		}
		if (exceptionTag != null)
			locals.push({type: I32});
		var body:Array<WasmInstruction> = [];
		if (frame != null) {
			var frameSize = WasmModuleSupport.align(WasmLayout.ROOT_VALUES_OFFSET + rootSlots.length * 4, 8),
				guardBuilder = new WasmFunctionBuilder(fn.name, fn.type);
			guardBuilder.emit(I32Const(rootLimit - frameSize));
			guardBuilder.emit(GlobalGet(rootTop));
			guardBuilder.emit(I32LtS);
			guardBuilder.if_(builder -> builder.emit(Unreachable));
			guardBuilder.emit(GlobalGet(rootTop));
			guardBuilder.emit(LocalTee(frame));
			guardBuilder.emit(I32Const(frameSize));
			guardBuilder.emit(I32Store(WasmLayout.ROOT_FRAME_SIZE_OFFSET));
			guardBuilder.emit(LocalGet(frame));
			guardBuilder.emit(I32Const(rootSlots.length));
			guardBuilder.emit(I32Store(WasmLayout.ROOT_COUNT_OFFSET));
			guardBuilder.emit(LocalGet(frame));
			guardBuilder.emit(I32Const(frameSize));
			guardBuilder.emit(I32Add);
			guardBuilder.emit(GlobalSet(rootTop));
			body = guardBuilder.body.copy();
		}
		for (index in 0...fn.body.length) {
			var instruction = fn.body[index];
			if (frame != null && mayCollectOrThrow(context, instruction) && !isTailCall(fn.body, index))
				appendRuntimeRootSnapshot(body, frame, rootSlots);
			if ((switch (instruction) {
				case Return: true;
				default: false;
			}) && frame != null) {
				emitRuntimeRootFrameRestore(body, frame, context);
			}
			body.push(instruction);
			if (runtimeNeutral && context.pendingExceptionFlag != null) {
				var callType = runtimeCallType(context.module, instruction);
				if (callType != null)
					appendRuntimePendingCheck(body, locals, fn, callType, frame, context);
			}
		}
		// Runtime helpers often use Wasm's implicit void return instead of an
		// explicit Return instruction. Balance their shadow-root frame on that
		// normal fallthrough path as well; otherwise each helper call permanently
		// consumes root-stack space until a later call traps at rootLimit.
		if (frame != null && (fn.body.length == 0 || (switch (fn.body[fn.body.length - 1]) {
			case Return: false;
			default: true;
		})))
			emitRuntimeRootFrameRestore(body, frame, context);
		if (exceptionTag != null) {
			final tag:Int = exceptionTag;
			var wrapper = new WasmFunctionBuilder(fn.name, fn.type);
			for (index in 0...locals.length)
				wrapper.local('local_$index', locals[index].type);
			wrapper.try_(builder -> {
				builder.emitAll(body);
				builder.emit(Catch(tag));
				builder.localSet(new WasmLocalRef(exceptionLocal));
				var activeFrame = frame;
				if (activeFrame != null)
					emitRuntimeRootFrameRestore(builder.body, activeFrame, context);
				builder.localGet(new WasmLocalRef(exceptionLocal));
				builder.emit(Throw(tag));
			});
			// Result-bearing runtime helpers terminate with explicit Return
			// instructions. Keep the unreachable marker for validation of those
			// result paths; void helpers may complete via implicit fallthrough.
			if (fn.type.results.length != 0)
				wrapper.emit(Unreachable);
			return wrapper.finish();
		}
		return WasmFunctionBuilder.fromRaw(fn.name, fn.type, locals, body);
	}

	static function isTailCall(body:Array<WasmInstruction>, index:Int):Bool
		return index + 1 < body.length && (switch body[index + 1] {
			case Return: true;
			default: false;
		});

	/**
	 * Conservative set of locals that may be read after at least one non-tail collecting call: any local read after the
	 * first non-tail call or anywhere inside a loop containing a non-tail call.
	 */
	static function localsLiveAcrossNonTailCalls(body:Array<WasmInstruction>,
			nonTailCalls:Array<Int>):Map<Int, Bool> {
		var firstCall = nonTailCalls[0],
			callSet:Map<Int, Bool> = [for (c in nonTailCalls) c => true],
			loopHasCall:Array<{start:Int, end:Int}> = [],
			stack:Array<{isLoop:Bool, start:Int, hasCall:Bool}> = [];
		for (i in 0...body.length) {
			switch body[i] {
				case Loop(_) | Block(_) | If(_) | Try(_):
					var isLoop = switch body[i] {
						case Loop(_): true;
						default: false;
					};
					stack.push({isLoop: isLoop, start: i, hasCall: false});
				case End:
					var top = stack.pop();
					if (top != null) {
						if (top.hasCall && stack.length > 0)
							stack[stack.length - 1].hasCall = true;
						if (top.isLoop && top.hasCall)
							loopHasCall.push({start: top.start, end: i});
					}
				default:
					if (callSet.exists(i) && stack.length > 0)
						stack[stack.length - 1].hasCall = true;
			}
		}
		var live:Map<Int, Bool> = [];
		for (i in 0...body.length) {
			switch body[i] {
				case LocalGet(local):
					if (i > firstCall) {
						live.set(local, true);
					} else {
						for (loop in loopHasCall)
							if (i >= loop.start && i <= loop.end) {
								live.set(local, true);
								break;
							}
					}
				default:
			}
		}
		return live;
	}

	/** Whether `instruction` calls something a shadow root frame must be current for: any call but one of a leaf. */
	static function mayCollectOrThrow(context:WasmLinearContext, instruction:WasmInstruction):Bool
		return switch instruction {
			case Call(index): !isRuntimeLeaf(context, index);
			case CallIndirect(_): true;
			default: false;
		};

	/**
	 * Whether the function at `index` is a runtime function that calls nothing and raises nothing, so it neither starts a
	 * collection nor leaves a frame to unwind. Only runtime functions count: a lowered function may be a cached unit,
	 * whose instructions are not here to read.
	 */
	static function isRuntimeLeaf(context:WasmLinearContext, index:Int):Bool {
		var module = context.module,
			position = index - module.imports.length;
		if (position < 0 || context.runtimePositions.indexOf(position) < 0)
			return false;
		var fn = module.functions[position];
		// The string pool materializes literals into its immortal arena below heapStart: no GC allocation or throw.
		if (fn.name == "__haxeon_string_literal")
			return true;
		if (fn.encodedBody != null || fn.body.length == 0 || fn.name.startsWith("__haxeon_gc_")
			|| fn.name == "__haxeon_alloc")
			return false;
		for (instruction in fn.body)
			switch instruction {
				case Call(_) | CallIndirect(_) | Throw(_) | GlobalSet(_):
					return false;
				default:
			}
		return true;
	}

	static function runtimeCallType(module:WasmModule, instruction:WasmInstruction):Null<WasmFunctionType>
		return switch instruction {
			case Call(index): module.functionType(index);
			case CallIndirect(typeIndex): module.functionTypeAt(typeIndex);
			default: null;
		};

	static function appendRuntimePendingCheck(body:Array<WasmInstruction>,
			locals:Array<compiler.backend.wasm.WasmModule.WasmLocal>, fn:WasmFunction,
			callType:WasmFunctionType, frame:Null<Int>, context:WasmLinearContext):Void {
		var pendingFlag = context.pendingExceptionFlag;
		if (pendingFlag == null)
			throw new InternalError("Runtime-neutral exception flag was not initialized");
		var resultLocals:Array<Int> = [];
		for (result in callType.results) {
			var index = fn.type.parameters.length + locals.length;
			locals.push({type: result});
			resultLocals.push(index);
		}
		for (index in 0...resultLocals.length)
			body.push(LocalSet(resultLocals[resultLocals.length - index - 1]));
		body.push(GlobalGet(pendingFlag));
		body.push(If(null));
		if (frame != null)
			emitRuntimeRootFrameRestore(body, frame, context);
		for (result in fn.type.results)
			for (instruction in runtimeZero(result))
				body.push(instruction);
		body.push(Return);
		body.push(End);
		for (local in resultLocals)
			body.push(LocalGet(local));
	}

	static function runtimeZero(type:WasmValueType):Array<WasmInstruction>
		return switch type {
			case I32 | Ref(_): [I32Const(0)];
			case I64: [I64Const(0)];
			case F32: [F32Const(0.0)];
			case F64: [F64Const(0.0)];
		};

	static function emitRuntimeRootFrameRestore(body:Array<WasmInstruction>, frame:Int,
			context:WasmLinearContext):Void {
		var rootTop = context.rootTop;
		// The frame starts where the root stack ended before it.
		body.push(LocalGet(frame));
		body.push(GlobalSet(rootTop));
	}

	static function appendRuntimeRootSnapshot(body:Array<WasmInstruction>, frame:Int, slots:Array<Int>):Void {
		for (index in 0...slots.length) {
			body.push(LocalGet(frame));
			body.push(LocalGet(slots[index]));
			body.push(I32Store(WasmLayout.ROOT_VALUES_OFFSET + index * 4));
		}
	}

	static function appendRuntime(body:Array<WasmInstruction>, instructions:Array<WasmInstruction>):Void
		for (instruction in instructions)
			body.push(instruction);

	static function addGcMark(context:WasmLinearContext):Int {
		var module = context.module,
			heapStart = context.heapStart,
			markStackTop = context.markStackTop;
		var type:WasmFunctionType = {parameters: [I32], results: []},
			builder = new WasmFunctionBuilder("__haxeon_gc_mark", type),
			index = builder.register(module),
			value = builder.parameter("value", 0),
			header = builder.local("header", I32),
			flags = builder.local("flags", I32),
			size = builder.local("size", I32),
			top = builder.local("top", I32);

		// Most words traced are null or not in the heap, so those leave first. A real block then costs one test of its
		// flags, which also skips what is already marked, before the rest of its header is checked.
		builder.returnIfI32LtS(value, heapStart + WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.returnIfNotAligned(value, 8);
		loadHeapTop(builder, context);
		builder.localTee(top);
		builder.localGet(value);
		builder.emit(I32LtS);
		builder.if_(builder -> builder.return_());

		builder.localGet(value);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.localTee(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_SIZE_FLAGS_OFFSET));
		builder.localTee(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_ALLOCATED | WasmLayout.GC_BLOCK_MARKED);
		builder.emit(I32And);
		builder.i32Const(WasmLayout.GC_BLOCK_ALLOCATED);
		builder.emit(I32Eq);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_OWNER_OFFSET));
		builder.i32Const(~WasmLayout.GC_BLOCK_OWNED_ARRAY);
		builder.emit(I32And);
		builder.localGet(value);
		builder.emit(I32Eq);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		// The block holds the header and ends inside the heap: one unsigned test.
		builder.localGet(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_SIZE_MASK);
		builder.emit(I32And);
		builder.localSet(size);
		builder.localGet(top);
		builder.localGet(value);
		builder.i32Sub();
		builder.localGet(size);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.emit(I32LtU);
		builder.if_(builder -> builder.return_());

		builder.localGet(header);
		builder.localGet(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_MARKED);
		builder.emit(I32Or);
		builder.emit(I32Store(0));

		builder.localGet(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_SCAN_REFERENCES);
		builder.emit(I32And);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.globalGet(builder.global(markStackTop));
		builder.i32Const(4);
		builder.i32Add();
		builder.emit(MemorySize);
		builder.i32Const(65536);
		builder.emit(I32Mul);
		builder.emit(I32LeS);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(1);
			builder.emit(MemoryGrow);
			builder.i32Const(-1);
			builder.emit(I32Eq);
			builder.if_(builder -> builder.emit(Unreachable));
		});

		builder.globalGet(builder.global(markStackTop));
		builder.localGet(header);
		builder.emit(I32Store(0));
		builder.globalGet(builder.global(markStackTop));
		builder.i32Const(4);
		builder.i32Add();
		builder.globalSet(builder.global(markStackTop));
		builder.return_();

		module.setFunction(index, builder.finish());
		return index;
	}

	static function addGcTrace(context:WasmLinearContext):Int {
		var module = context.module,
			mark = context.markFunction;
		var type:WasmFunctionType = {parameters: [I32], results: []},
			builder = new WasmFunctionBuilder("__haxeon_gc_trace", type),
			index = builder.register(module),
			value = builder.parameter("value", 0),
			header = builder.local("header", I32),
			typeId = builder.local("typeId", I32),
			entryCount = builder.local("entryCount", I32),
			entryIndex = builder.local("entryIndex", I32),
			backingOwner = builder.local("backingOwner", I32),
			enumConstructor = builder.local("enumConstructor", I32),
			desc = builder.local("desc", I32),
			low = builder.local("low", I32),
			high = builder.local("high", I32),
			mid = builder.local("mid", I32),
			key = builder.local("key", I32),
			child = builder.local("child", I32);
		builder.localGet(value);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.localSet(header);
		// Array backing blocks keep their owner in their last word. Trace only the active logical entries.
		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_OWNER_OFFSET));
		builder.i32Const(WasmLayout.GC_BLOCK_OWNED_ARRAY);
		builder.emit(I32And);
		builder.if_(builder -> {
			builder.localGet(header);
			loadBlockSize(builder, header);
			builder.i32Add();
			builder.i32Const(WasmLayout.GC_BLOCK_OWNER_WORD_SIZE);
			builder.i32Sub();
			builder.emit(I32Load(0));
			builder.localSet(backingOwner);
			appendGcBackingTraceCase(builder, backingOwner, context.module.runtimeTypeId(Array(Dyn)),
				builder -> {
					appendGcArrayContents(builder, value, backingOwner, entryCount, entryIndex, mark);
				});
			appendGcConservativeTrace(builder, value, header, entryCount, entryIndex, mark);
			builder.return_();
		});

		// Look up the object's type id in the dense class table, falling back to the sorted sparse table.
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.localSet(typeId);
		builder.i32Const(0);
		builder.localSet(desc);
		WasmLinearTables.emitDenseClassLookup(builder, typeId, context.gcTraceDenseTable, context.gcTraceDenseCount,
			key, found -> {
				builder.localGet(found);
				builder.localSet(desc);
			});
		if (context.gcTraceSparseCount > 0) {
			builder.localGet(desc);
			builder.i32Eqz();
			builder.if_(builder -> {
				WasmLinearTables.emitSortedPairLookup(builder, typeId, context.gcTraceSparseTable,
					context.gcTraceSparseCount, low, high, mid, entryCount, key, row -> {
						builder.localGet(row);
						builder.emit(I32Load(4));
						builder.localSet(desc);
					});
			});
		}
		builder.localGet(desc);
		builder.if_(builder -> {
			builder.localGet(desc);
			builder.i32Const(TRACE_LEAF);
			builder.emit(I32Eq);
			builder.if_(builder -> builder.return_());
			if (context.gcTraceHasNativeLayout) {
				builder.localGet(desc);
				builder.i32Const(TRACE_NATIVE_LAYOUT);
				builder.emit(I32Eq);
				builder.if_(builder -> {
					// A nested flat-value view keeps its owning root object alive in header word one.
					builder.localGet(value);
					builder.emit(I32Load(4));
					builder.localTee(backingOwner);
					builder.if_(builder -> {
						builder.localGet(backingOwner);
						builder.call(builder.functionRef(mark));
					});
					builder.return_();
				});
			}
			if (context.gcTraceHasEnumDescriptors) {
				builder.localGet(desc);
				builder.i32Const(1);
				builder.emit(I32And);
				builder.if_(builder -> {
					// Enum descriptor: [u32 caseCount, u32 caseDesc_0, ...].
					builder.localGet(desc);
					builder.i32Const(1);
					builder.i32Sub();
					builder.localSet(desc);
					builder.localGet(value);
					builder.emit(I32Load(WasmLayout.HEADER_SIZE));
					builder.localTee(enumConstructor);
					builder.localGet(desc);
					builder.emit(I32Load(0));
					builder.emit(I32LtU);
					builder.i32Eqz();
					builder.if_(builder -> builder.return_());
					builder.localGet(desc);
					builder.localGet(enumConstructor);
					builder.i32Const(2);
					builder.emit(I32Shl);
					builder.i32Add();
					builder.emit(I32Load(4));
					builder.localTee(desc);
					builder.i32Eqz();
					builder.if_(builder -> builder.return_());
				});
			}
			// Offset list: [u16 count, u16 offset_0, ...].
			builder.localGet(desc);
			builder.emit(I32Load16U(0));
			builder.localSet(entryCount);
			builder.i32Const(0);
			builder.localSet(entryIndex);
			builder.block(builder -> builder.loop(builder -> {
				builder.localGet(entryIndex);
				builder.localGet(entryCount);
				builder.emit(I32LtS);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(value);
				builder.localGet(desc);
				builder.localGet(entryIndex);
				builder.i32Const(1);
				builder.emit(I32Shl);
				builder.i32Add();
				builder.emit(I32Load16U(2));
				builder.i32Add();
				builder.emit(I32Load(0));
				emitMarkNonNull(builder, child, mark);
				builder.localGet(entryIndex);
				builder.i32Const(1);
				builder.i32Add();
				builder.localSet(entryIndex);
				builder.emit(Br(0));
			}));
			builder.return_();
		});

		// Byte views and arrays inspect auxiliary marker words before tracing.
		if (usesBytesViews(context))
			for (bytesType in [Bytes, ManagedBytes])
				appendGcTraceCase(builder, value, context.module.runtimeTypeId(bytesType), builder -> {
					builder.localGet(value);
					builder.emit(I32Load(WasmLayout.BYTES_VIEW_MARKER_OFFSET));
					builder.i32Const(WasmLayout.BYTES_VIEW_MAGIC);
					builder.emit(I32Eq);
					builder.if_(builder -> {
						builder.localGet(value);
						builder.emit(I32Load(WasmLayout.BYTES_VIEW_OWNER_OFFSET));
						builder.call(builder.functionRef(mark));
						builder.localGet(value);
						builder.emit(I32Load(WasmLayout.BYTES_VIEW_ROOTS_OFFSET));
						builder.call(builder.functionRef(mark));
					});
				});
		var hasValueArrays = WasmLinearValueArrays.uses(context.program, context.usedNatives);
		appendGcTraceCase(builder, value, context.module.runtimeTypeId(Array(Dyn)), builder -> {
			builder.localGet(value);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.call(builder.functionRef(mark));
			if (hasValueArrays) {
				builder.localGet(value);
				builder.emit(I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET));
				builder.i32Const(WasmLayout.VALUE_ARRAY_MARKER);
				builder.emit(I32Eq);
				builder.if_(builder -> {
					for (offset in [
						WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET,
						WasmLayout.VALUE_ARRAY_READ_BRIDGE_OFFSET,
						WasmLayout.VALUE_ARRAY_WRITE_BRIDGE_OFFSET,
						WasmLayout.VALUE_ARRAY_ACCEPTS_BRIDGE_OFFSET,
						WasmLayout.VALUE_ARRAY_FORWARD_HEADER_OFFSET
					]) {
						builder.localGet(value);
						builder.emit(I32Load(offset));
						builder.call(builder.functionRef(mark));
					}
				});
			}
		});
		appendGcConservativeTrace(builder, value, header, entryCount, entryIndex, mark);
		builder.return_();
		module.setFunction(index, builder.finish());
		return index;
	}

	static function usesBytesViews(context:WasmLinearContext):Bool {
		var used = context.usedNatives;
		for (native in context.program.natives) {
			if (used != null && !used.exists(native.name))
				continue;
			switch native.symbol {
				case "__bytes_view", "structSlice", "structStorage":
					return true;
				default:
			}
		}
		return false;
	}

	/** Marks the word on the stack unless it is null, as most reference fields of a small object are. */
	static function emitMarkNonNull(builder:WasmFunctionBuilder, child:WasmLocalRef, mark:Int):Void {
		builder.localTee(child);
		builder.if_(builder -> {
			builder.localGet(child);
			builder.call(builder.functionRef(mark));
		});
	}

	static function appendGcTraceCase(builder:WasmFunctionBuilder, value:WasmLocalRef, id:Int,
			traceBody:(WasmFunctionBuilder) -> Void):Void {
		builder.localGet(value);
		builder.emit(I32Load(0));
		builder.i32Const(id);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			traceBody(builder);
			builder.return_();
		});
	}

	static function appendGcBackingTraceCase(builder:WasmFunctionBuilder, backingType:WasmLocalRef, id:Int,
			traceBody:(WasmFunctionBuilder) -> Void):Void {
		builder.localGet(backingType);
		builder.emit(I32Load(0));
		builder.i32Const(id);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			traceBody(builder);
			builder.return_();
		});
	}

	static function appendGcArrayContents(builder:WasmFunctionBuilder, backing:WasmLocalRef, owner:WasmLocalRef,
			entryCount:WasmLocalRef,
			entryIndex:WasmLocalRef, mark:Int):Void {
		builder.localGet(owner);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(entryCount);
		builder.localGet(owner);
		builder.emit(I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET));
		builder.i32Const(WasmLayout.VALUE_ARRAY_MARKER);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(entryCount);
			builder.localGet(owner);
			builder.emit(I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET));
			builder.emit(I32Mul);
			builder.localSet(entryCount);
		});
		// An old backing block its array has since replaced is traced from a dirty card: the array's length is then
		// that of the new one.
		builder.localGet(backing);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.emit(I32Load(WasmLayout.GC_BLOCK_SIZE_FLAGS_OFFSET));
		builder.i32Const(WasmLayout.GC_BLOCK_SIZE_MASK);
		builder.emit(I32And);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE + WasmLayout.GC_BLOCK_OWNER_WORD_SIZE);
		builder.i32Sub();
		builder.i32Const(2);
		builder.emit(I32ShrU);
		builder.localTee(entryIndex);
		builder.localGet(entryCount);
		builder.emit(I32LtU);
		builder.if_(builder -> {
			builder.localGet(entryIndex);
			builder.localSet(entryCount);
		});
		builder.i32Const(0);
		builder.localSet(entryIndex);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(entryIndex);
				builder.localGet(entryCount);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(backing);
					builder.localGet(entryIndex);
					builder.i32Const(4);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(I32Load(0));
					builder.call(builder.functionRef(mark));
					builder.localGet(entryIndex);
					builder.i32Const(1);
					builder.i32Add();
					builder.localSet(entryIndex);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
	}

	static function appendGcConservativeTrace(builder:WasmFunctionBuilder, value:WasmLocalRef, header:WasmLocalRef,
			entryCount:WasmLocalRef,
			entryIndex:WasmLocalRef, mark:Int):Void {
		loadBlockSize(builder, header);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.localSet(entryCount);
		builder.i32Const(0);
		builder.localSet(entryIndex);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(entryIndex);
				builder.localGet(entryCount);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					builder.localGet(value);
					builder.localGet(entryIndex);
					builder.i32Add();
					builder.emit(I32Load(0));
					builder.call(builder.functionRef(mark));
					builder.localGet(entryIndex);
					builder.i32Const(4);
					builder.i32Add();
					builder.localSet(entryIndex);
					builder.emit(Br(1));
				}, builder -> builder.emit(Br(2)));
			});
		});
	}

	/** Marks from the shadow stack and root globals, then lets the C runtime sweep (native/wasm/heap.c). */
	static function defineGcCollector(context:WasmLinearContext):Void {
		var module = context.module,
			rootTop = context.rootTop,
			mark = context.markFunction,
			trace = context.traceFunction,
			markStackTop = context.markStackTop,
			rootGlobals = context.rootGlobals;
		var type:WasmFunctionType = {parameters: [], results: []},
			builder = new WasmFunctionBuilder("__haxeon_gc_collect", type),
			rootFrame = builder.local("rootFrame", I32),
			rootCount = builder.local("rootCount", I32),
			rootIndex = builder.local("rootIndex", I32),
			pendingBlock = builder.local("pendingBlock", I32);
		// The mark stack grows from the top of the heap.
		loadHeapTop(builder, context);
		builder.globalSet(builder.global(markStackTop));
		builder.i32Const(context.heapState);
		builder.call(builder.functionRef(context.heapBeginFunction));
		builder.i32Const(context.rootBase);
		builder.localSet(rootFrame);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.globalGet(builder.global(rootTop));
				builder.localGet(rootFrame);
				builder.emit(I32LeS);
				builder.ifElse(builder -> {
					builder.emit(Br(2));
				}, builder -> {
					builder.localGet(rootFrame);
					builder.emit(I32Load(WasmLayout.ROOT_COUNT_OFFSET));
					builder.localSet(rootCount);
					builder.i32Const(0);
					builder.localSet(rootIndex);
					builder.block(builder -> {
						builder.loop(builder -> {
							builder.localGet(rootIndex);
							builder.localGet(rootCount);
							builder.emit(I32LtS);
							builder.ifElse(builder -> {
								builder.localGet(rootFrame);
								builder.i32Const(WasmLayout.ROOT_VALUES_OFFSET);
								builder.i32Add();
								builder.localGet(rootIndex);
								builder.i32Const(4);
								builder.emit(I32Mul);
								builder.i32Add();
								builder.emit(I32Load(0));
								builder.call(builder.functionRef(mark));
								builder.localGet(rootIndex);
								builder.i32Const(1);
								builder.i32Add();
								builder.localSet(rootIndex);
								builder.emit(Br(1));
							}, builder -> {
								builder.emit(Br(2));
							});
						});
					});
					builder.localGet(rootFrame);
					builder.localGet(rootFrame);
					builder.emit(I32Load(WasmLayout.ROOT_FRAME_SIZE_OFFSET));
					builder.i32Add();
					builder.localSet(rootFrame);
					builder.emit(Br(1));
				});
			});
		});
		for (global in rootGlobals) {
			builder.globalGet(builder.global(global));
			builder.call(builder.functionRef(mark));
		}
		// A minor collection also traces the old blocks written since the last one.
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.i32Const(context.heapState);
				builder.call(builder.functionRef(context.heapRememberedFunction));
				builder.localTee(pendingBlock);
				builder.i32Eqz();
				builder.emit(BrIf(1));
				builder.localGet(pendingBlock);
				builder.call(builder.functionRef(trace));
				builder.emit(Br(0));
			});
		});
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.globalGet(builder.global(markStackTop));
				loadHeapTop(builder, context);
				builder.emit(I32LeS);
				builder.emit(BrIf(1));
				builder.globalGet(builder.global(markStackTop));
				builder.i32Const(4);
				builder.i32Sub();
				builder.globalSet(builder.global(markStackTop));
				builder.globalGet(builder.global(markStackTop));
				builder.emit(I32Load(0));
				builder.localSet(pendingBlock);
				builder.globalGet(builder.global(markStackTop));
				builder.i32Const(0);
				builder.emit(I32Store(0));
				builder.localGet(pendingBlock);
				builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
				builder.i32Add();
				builder.call(builder.functionRef(trace));
				builder.emit(Br(0));
			});
		});
		builder.i32Const(context.heapState);
		builder.call(builder.functionRef(context.heapSweepFunction));
		builder.return_();
		module.setFunction(context.collectorFunction, builder.finish());
	}

	/** Pushes the size of the block whose header is at `header`, including it. */
	static function loadBlockSize(builder:WasmFunctionBuilder, header:WasmLocalRef):Void {
		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_SIZE_FLAGS_OFFSET));
		builder.i32Const(WasmLayout.GC_BLOCK_SIZE_MASK);
		builder.emit(I32And);
	}

	/**
		Makes the block at local `backing` an array backing block of the array in local `owner`. It must have been
		allocated with `GC_BLOCK_OWNER_WORD_SIZE` bytes beyond what the elements take, and since then nothing may
		have collected.
	 **/
	public static function appendGcContainerOwner(body:Array<WasmInstruction>, backing:Int, owner:Int):Void {
		WasmLinearRuntime.append(body, [
			LocalGet(backing),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE - WasmLayout.GC_BLOCK_OWNER_OFFSET),
			I32Sub,
			LocalGet(backing),
			I32Const(WasmLayout.GC_BLOCK_OWNED_ARRAY),
			I32Or,
			I32Store(0),
			// The block's last word.
			LocalGet(backing),
			LocalGet(backing),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			I32Load(WasmLayout.GC_BLOCK_SIZE_FLAGS_OFFSET),
			I32Const(WasmLayout.GC_BLOCK_SIZE_MASK),
			I32And,
			I32Add,
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE + WasmLayout.GC_BLOCK_OWNER_WORD_SIZE),
			I32Sub,
			LocalGet(owner),
			I32Store(0)
		]);
	}

	/** Stops the collector scanning the block at local `backing`, whose payload holds no references. */
	public static function appendGcClearScanReferences(body:Array<WasmInstruction>, backing:Int):Void {
		WasmLinearRuntime.append(body, [
			LocalGet(backing),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			LocalGet(backing),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			I32Load(WasmLayout.GC_BLOCK_SIZE_FLAGS_OFFSET),
			I32Const(WasmLayout.GC_BLOCK_CLEAR_SCAN_MASK),
			I32And,
			I32Store(WasmLayout.GC_BLOCK_SIZE_FLAGS_OFFSET)
		]);
	}
}
