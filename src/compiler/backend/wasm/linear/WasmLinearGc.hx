package compiler.backend.wasm.linear;

import compiler.ir.model.IrTypeTools;
import compiler.core.InternalError;
import compiler.ir.model.Ir.IrType;
import compiler.runtime.RuntimeType;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmFunctionBuilder.WasmLocalRef;

class WasmLinearGc {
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
			rootFrameTop = context.rootFrameTop,
			rootLimit = context.rootLimit,
			exceptionTag = context.exceptionTag,
			runtimeNeutral = context.options.wasmRuntimeNeutral == true;
		var rootSlots:Array<Int> = [];
		for (index in 0...fn.type.parameters.length)
			if ((switch (fn.type.parameters[index]) {
				case I32: true;
				default: false;
			}))
				rootSlots.push(index);
		for (index in 0...fn.locals.length)
			if ((switch (fn.locals[index].type) {
				case I32: true;
				default: false;
			}))
				rootSlots.push(fn.type.parameters.length + index);
		// A collection only starts inside a call, so the frame has to be current at each call and nowhere else; a helper
		// that makes no call needs no frame at all.
		var makesCalls = false;
		for (instruction in fn.body)
			if (isRuntimeCall(instruction) || isRuntimeIndirectCall(instruction)) {
				makesCalls = true;
				break;
			}
		if (!makesCalls || (rootSlots.length == 0 && !runtimeNeutral))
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
			var frameSize = WasmModuleSupport.align(12 + rootSlots.length * 4, 8),
				guardBuilder = new WasmFunctionBuilder(fn.name, fn.type);
			guardBuilder.emit(GlobalGet(rootTop));
			guardBuilder.emit(I32Const(frameSize));
			guardBuilder.emit(I32Add);
			guardBuilder.emit(I32Const(rootLimit));
			guardBuilder.emit(I32LeS);
			guardBuilder.emit(I32Eqz);
			guardBuilder.if_(builder -> builder.emit(Unreachable));
			guardBuilder.emit(GlobalGet(rootTop));
			guardBuilder.emit(LocalTee(frame));
			guardBuilder.emit(GlobalGet(rootTop));
			guardBuilder.emit(I32Store(WasmLayout.ROOT_PREVIOUS_TOP_OFFSET));
			guardBuilder.emit(LocalGet(frame));
			guardBuilder.emit(GlobalGet(rootFrameTop));
			guardBuilder.emit(I32Store(WasmLayout.ROOT_PREVIOUS_FRAME_OFFSET));
			guardBuilder.emit(LocalGet(frame));
			guardBuilder.emit(I32Const(rootSlots.length));
			guardBuilder.emit(I32Store(WasmLayout.ROOT_COUNT_OFFSET));
			guardBuilder.emit(LocalGet(frame));
			guardBuilder.emit(I32Const(frameSize));
			guardBuilder.emit(I32Add);
			guardBuilder.emit(GlobalSet(rootTop));
			guardBuilder.emit(LocalGet(frame));
			guardBuilder.emit(GlobalSet(rootFrameTop));
			body = guardBuilder.body.copy();
		}
		for (instruction in fn.body) {
			if (frame != null && (isRuntimeCall(instruction) || isRuntimeIndirectCall(instruction)))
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
			var wrapper = new WasmFunctionBuilder(fn.name, fn.type);
			for (index in 0...locals.length)
				wrapper.local('local_$index', locals[index].type);
			wrapper.try_(builder -> {
				builder.emitAll(body);
				builder.emit(Catch(exceptionTag));
				builder.localSet(new WasmLocalRef(exceptionLocal));
				if (frame != null)
					emitRuntimeRootFrameRestore(builder.body, frame, context);
				builder.localGet(new WasmLocalRef(exceptionLocal));
				builder.emit(Throw(exceptionTag));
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

	static function isRuntimeIndirectCall(instruction:WasmInstruction):Bool
		return switch instruction {
			case CallIndirect(_): true;
			default: false;
		};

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
		var rootTop = context.rootTop, rootFrameTop = context.rootFrameTop;
		body.push(LocalGet(frame));
		body.push(I32Load(WasmLayout.ROOT_PREVIOUS_TOP_OFFSET));
		body.push(GlobalSet(rootTop));
		body.push(LocalGet(frame));
		body.push(I32Load(WasmLayout.ROOT_PREVIOUS_FRAME_OFFSET));
		body.push(GlobalSet(rootFrameTop));
	}

	static function isRuntimeCall(instruction:WasmInstruction):Bool
		return switch instruction {
			case Call(_): true;
			default: false;
		};

	static function appendRuntimeRootSnapshot(body:Array<WasmInstruction>, frame:Int, slots:Array<Int>):Void {
		for (index in 0...slots.length) {
			body.push(LocalGet(frame));
			body.push(I32Const(WasmLayout.ROOT_VALUES_OFFSET + index * 4));
			body.push(I32Add);
			body.push(LocalGet(slots[index]));
			body.push(I32Store(0));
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
			size = builder.local("size", I32);

		builder.returnIfZero(value);

		builder.returnIfI32LtS(value, heapStart + WasmLayout.GC_BLOCK_HEADER_SIZE);

		builder.returnIfNotAligned(value, 8);

		builder.localGet(value);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.localSet(header);
		loadHeapTop(builder, context);
		builder.localGet(header);
		builder.emit(I32LeS);
		builder.if_(builder -> builder.return_());

		builder.localGet(value);
		loadHeapTop(builder, context);
		builder.emit(I32LeS);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_FLAGS_OFFSET));
		builder.localSet(flags);
		builder.localGet(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_MAGIC_MASK);
		builder.emit(I32And);
		builder.i32Const(WasmLayout.GC_BLOCK_MAGIC);
		builder.emit(I32Eq);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_ALLOCATED);
		builder.emit(I32And);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_OWNER_OFFSET));
		builder.localGet(value);
		builder.emit(I32Eq);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_SIZE_OFFSET));
		builder.localSet(size);
		builder.localGet(size);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.emit(I32LtS);
		builder.if_(builder -> builder.return_());

		builder.localGet(size);
		builder.i32Const(7);
		builder.emit(I32And);
		builder.i32Eqz();
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(size);
		loadHeapTop(builder, context);
		builder.localGet(header);
		builder.i32Sub();
		builder.emit(I32LeS);
		builder.i32Eqz();
		builder.if_(builder -> builder.return_());

		builder.localGet(flags);
		builder.i32Const(WasmLayout.GC_BLOCK_MARKED);
		builder.emit(I32And);
		builder.if_(builder -> builder.return_());

		builder.localGet(header);
		builder.i32Const(WasmLayout.GC_BLOCK_FLAGS_OFFSET);
		builder.i32Add();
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
			program = context.program,
			layout = context.layout,
			mark = context.markFunction;
		var type:WasmFunctionType = {parameters: [I32], results: []},
			builder = new WasmFunctionBuilder("__haxeon_gc_trace", type),
			index = builder.register(module),
			value = builder.parameter("value", 0),
			header = builder.local("header", I32),
			_ = builder.local("unused", I32),
			entryCount = builder.local("entryCount", I32),
			entryIndex = builder.local("entryIndex", I32),
			backingOwner = builder.local("backingOwner", I32),
			enumConstructor = builder.local("enumConstructor", I32);
		builder.localGet(value);
		builder.i32Const(WasmLayout.GC_BLOCK_HEADER_SIZE);
		builder.i32Sub();
		builder.localSet(header);
		var mapNames:Array<String> = [];
		for (native in program.natives) {
			var parts = WasmModuleSupport.mapNativeParts(native.name);
			if (parts != null && parts.operation == "alloc" && mapNames.indexOf(parts.mapName) < 0)
				mapNames.push(parts.mapName);
		}
		mapNames.sort(Reflect.compare);

		// Array and map backing blocks keep their owner in the auxiliary block
		// link while allocated. Trace only the active logical entries.
		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_LINK_OFFSET));
		builder.localTee(backingOwner);
		builder.i32Eqz();
		builder.ifElse(_ -> {}, builder -> {
			appendGcBackingTraceCase(builder, backingOwner, context.module.runtimeTypeId(Array(Dyn)),
				builder -> {
					appendGcArrayContents(builder, value, backingOwner, entryCount, entryIndex, mark);
				});
			for (mapName in mapNames)
				appendGcBackingTraceCase(builder, backingOwner, context.module.runtimeTypeId(Abstract(mapName)),
					builder -> {
						appendGcMapContents(builder, value, backingOwner, entryCount, entryIndex, mark, mapName);
					});
			appendGcConservativeTrace(builder, value, header, entryCount, entryIndex, mark);
			builder.return_();
		});

		// Primitive boxes are leaves. Byte views trace their backing owner; other
		// known layouts are traced from declared reference fields.
		var leafTypes:Array<IrType> = [I32, Bool, I64, F64, RawPtr, TypeRef, Abstract("native_callback")];
		for (leaf in leafTypes)
			appendGcTraceCase(builder, value, context.module.runtimeTypeId(leaf), _ -> {});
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
		for (object in program.objects)
			appendGcTraceCase(builder, value, context.module.runtimeTypeId(Obj(object.name)), builder -> {
				if (object.nativeLayout != null) {
					// A nested flat-value view keeps its owning root object alive in header word one.
					builder.localGet(value);
					builder.emit(I32Load(4));
					builder.localTee(backingOwner);
					builder.i32Eqz();
					builder.ifElse(_ -> {}, builder -> {
						builder.localGet(backingOwner);
						builder.call(builder.functionRef(mark));
					});
				} else
					for (field in layout.object(object.name).fields)
						if (WasmTarget.isReference(IrTypeTools.valueType(field.type))) {
							builder.localGet(value);
							builder.emit(I32Load(field.offset));
							builder.call(builder.functionRef(mark));
						}
			});
		for (enumDecl in program.enums) {
			var enumLayout = layout.enumType(enumDecl.name);
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.i32Const(context.module.runtimeTypeId(Enum(enumDecl.name)));
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.localGet(value);
				builder.emit(I32Load(WasmLayout.HEADER_SIZE));
				builder.localSet(enumConstructor);
				for (caseIndex in 0...enumLayout.cases.length) {
					builder.localGet(enumConstructor);
					builder.i32Const(caseIndex);
					builder.emit(I32Eq);
					builder.if_(builder -> {
						for (fieldIndex in 0...enumLayout.cases[caseIndex].length) {
							var field = layout.enumField(enumDecl.name, caseIndex, fieldIndex);
							if (WasmTarget.isReference(IrTypeTools.valueType(field.type))) {
								builder.localGet(value);
								builder.emit(I32Load(field.offset));
								builder.call(builder.functionRef(mark));
							}
						}
						builder.return_();
					});
				}
				builder.return_();
			});
		}
		for (mapName in mapNames)
			appendGcTraceCase(builder, value, context.module.runtimeTypeId(Abstract(mapName)), builder -> {
				for (offset in [WasmLayout.MAP_ENTRIES_OFFSET, WasmLayout.MAP_WALK_OFFSET]) {
					builder.localGet(value);
					builder.emit(I32Load(offset));
					builder.call(builder.functionRef(mark));
				}
			});
		var walks = mapNames.length > 0;
		for (native in program.natives)
			if (RuntimeType.walkOperation(native.symbol) != null)
				walks = true;
		if (walks)
			appendGcTraceCase(builder, value, context.module.runtimeTypeId(WasmLinearMaps.MAP_WALK_TYPE),
				builder -> {
					for (offset in [WasmLayout.MAP_WALK_NEXT_OFFSET, WasmLayout.MAP_WALK_DROPS_OFFSET]) {
						builder.localGet(value);
						builder.emit(I32Load(offset));
						builder.call(builder.functionRef(mark));
					}
				});
		appendGcTraceCase(builder, value, context.module.runtimeTypeId(Array(Dyn)), builder -> {
			builder.localGet(value);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.call(builder.functionRef(mark));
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
		});
		appendGcTraceCase(builder, value, context.module.runtimeTypeId(Abstract("realtime_iterator")),
			builder -> {
				builder.localGet(value);
				builder.emit(I32Load(WasmLayout.ITERATOR_ARRAY_OFFSET));
				builder.call(builder.functionRef(mark));
			});
		appendGcTraceCase(builder, value, WasmLayout.CLOSURE_TYPE_ID, builder -> {
			builder.localGet(value);
			builder.emit(I32Load(WasmLayout.CLOSURE_RECEIVER_OFFSET));
			builder.call(builder.functionRef(mark));
		});
		appendGcConservativeTrace(builder, value, header, entryCount, entryIndex, mark);
		builder.return_();
		module.setFunction(index, builder.finish());
		return index;
	}

	static function appendGcTraceCase(builder:WasmFunctionBuilder, value:WasmLocalRef, id:Int,
			traceBody:WasmFunctionBuilder->Void):Void {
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
			traceBody:WasmFunctionBuilder->Void):Void {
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

	static function appendGcMapContents(builder:WasmFunctionBuilder, backing:WasmLocalRef, owner:WasmLocalRef,
			entryCount:WasmLocalRef,
			entryIndex:WasmLocalRef, mark:Int, mapName:String):Void {
		var keyType = WasmLinearMaps.keyTypeOf(mapName),
			valueType = WasmLinearMaps.valueTypeOf(mapName),
			entrySize = WasmLinearMaps.entrySizeOf(valueType),
			valueOffset = WasmLinearMaps.valueOffsetOf(valueType);
		builder.localGet(owner);
		builder.emit(I32Load(WasmLayout.MAP_USED_OFFSET));
		builder.localSet(entryCount);
		builder.i32Const(0);
		builder.localSet(entryIndex);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(entryIndex);
				builder.localGet(entryCount);
				builder.emit(I32LtS);
				builder.ifElse(builder -> {
					if (WasmTarget.isReference(keyType)) {
						builder.localGet(backing);
						builder.localGet(entryIndex);
						builder.i32Const(entrySize);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.emit(I32Load(0));
						builder.call(builder.functionRef(mark));
					}
					if (WasmTarget.isReference(valueType)) {
						builder.localGet(backing);
						builder.localGet(entryIndex);
						builder.i32Const(entrySize);
						builder.emit(I32Mul);
						builder.i32Add();
						builder.emit(I32Load(valueOffset));
						builder.call(builder.functionRef(mark));
					}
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
		builder.localGet(header);
		builder.emit(I32Load(WasmLayout.GC_BLOCK_SIZE_OFFSET));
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
			rootFrameTop = context.rootFrameTop,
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
		builder.globalGet(builder.global(rootFrameTop));
		builder.localSet(rootFrame);
		builder.block(builder -> {
			builder.loop(builder -> {
				builder.localGet(rootFrame);
				builder.i32Eqz();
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
					builder.emit(I32Load(WasmLayout.ROOT_PREVIOUS_FRAME_OFFSET));
					builder.localSet(rootFrame);
					builder.emit(Br(1));
				});
			});
		});
		for (global in rootGlobals) {
			builder.globalGet(builder.global(global));
			builder.call(builder.functionRef(mark));
		}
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

	public static function appendGcContainerOwner(body:Array<WasmInstruction>, backing:Int, owner:Int):Void {
		WasmLinearRuntime.append(body, [
			LocalGet(backing),
			I32Const(WasmLayout.GC_BLOCK_HEADER_SIZE),
			I32Sub,
			I32Const(WasmLayout.GC_BLOCK_LINK_OFFSET),
			I32Add,
			LocalGet(owner),
			I32Store(0)
		]);
	}
}
