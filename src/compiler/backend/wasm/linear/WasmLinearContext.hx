package compiler.backend.wasm.linear;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.incremental.WasmUnitCache.WasmUnitLiterals;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.core.InternalError;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;

/** Fully prepared module state used while generating Linear32 runtime functions. */
typedef WasmLinearContextState = {
	final functions:Map<String, Int>;
	final globals:Map<String, Int>;
	final rootGlobals:Array<Int>;
	final strings:Map<String, Int>;
	final heapStart:Int;
	final rootBase:Int;
	final rootTop:Int;
	final rootLimit:Int;
	final markStackTop:Int;
	final heapState:Int;

	/** Where the reflection table lives, how many rows it has, and its bytes (WasmLinearReflection). */
	final reflectionTable:Int;

	final reflectionCount:Int;
	final reflectionBytes:Null<std.bytes.Bytes>;
}

/** Shared state used while generating the Linear32 runtime functions. */
class WasmLinearContext {
	public final module:WasmModule;
	public final program:IrProgram;
	public final layout:WasmLayout;
	public final options:BackendOptions;

	public final functions:Map<String, Int>;
	public final globals:Map<String, Int>;
	public final rootGlobals:Array<Int>;
	public final strings:Map<String, Int>;

	public final heapStart:Int;
	public final rootBase:Int;
	public final rootTop:Int;
	public final rootLimit:Int;
	public final markStackTop:Int;

	/** Address of the C runtime's hx_heap (WasmLayout.HEAP_STATE_*). */
	public final heapState:Int;

	public final reflectionTable:Int;
	public final reflectionCount:Int;
	public final reflectionBytes:Null<std.bytes.Bytes>;

	public var enumStringDescriptors:Null<EnumStringDescriptors>;
	public var enumStringTable:Int = 0;
	public var enumStringRows:Int = 0;
	public var gcTraceDenseTable:Int = 0;
	public var gcTraceDenseCount:Int = 0;
	public var gcTraceSparseTable:Int = 0;
	public var gcTraceSparseCount:Int = 0;
	public var gcTraceHasNativeLayout:Bool = false;
	public var gcTraceHasEnumDescriptors:Bool = false;
	public var classNameTable:Int = 0;
	public var classNameCount:Int = 0;
	public var arrayTypeNameSparseTable:Int = 0;
	public var arrayTypeNameSparseCount:Int = 0;
	public var markFunction:Int = -1;
	public var traceFunction:Int = -1;
	public var collectorFunction:Int = -1;

	public var heapBeginFunction:Int = -1;
	public var heapRememberedFunction:Int = -1;
	public var heapAllocFunction:Int = -1;
	public var heapSweepFunction:Int = -1;
	public var allocatorFunction:Int = -1;
	public var exceptionTag:Null<Int> = null;
	public var pendingExceptionFlag:Null<Int>;
	public var pendingExceptionValue:Null<Int>;
	public var fuelChargeFunction:Null<Int>;
	public var stringPool:Null<compiler.backend.wasm.WasmStringPool>;
	public var stringPoolFn:Int = -1;

	/** Every literal a lowered body passes to the pool by id, repeats included, for the unit cache. */
	final literalLog:Array<String> = [];

	/** The natives the program declares, by name, for the runtime functions built from them. */
	public final natives:Map<String, IrNative> = [];

	/** Positions of the runtime's functions, which the module builder wraps for the collector once all are built. */
	public final runtimePositions:Array<Int> = [];

	final runtimePositionNoted:Map<Int, Bool> = [];

	/** The dynamic-view array runtime, made on its first operation. */
	public var dynamicArrays:Null<WasmLinearDynamicArrays>;

	/** Reachable IR functions, used natives, and live named objects (for dead-runtime pruning). */
	public var reachable:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	public var usedNatives:Null<Map<String, Bool>>;
	public var liveNamedObjects:Null<Map<String, Bool>>;

	var defining = 0;

	public function new(module:WasmModule, program:IrProgram, layout:WasmLayout, options:BackendOptions,
			state:WasmLinearContextState) {
		this.module = module;
		this.program = program;
		this.layout = layout;
		this.options = options;
		functions = state.functions;
		globals = state.globals;
		rootGlobals = state.rootGlobals;
		strings = state.strings;
		heapStart = state.heapStart;
		rootBase = state.rootBase;
		rootTop = state.rootTop;
		rootLimit = state.rootLimit;
		markStackTop = state.markStackTop;
		heapState = state.heapState;
		reflectionTable = state.reflectionTable;
		reflectionCount = state.reflectionCount;
		reflectionBytes = state.reflectionBytes;
		for (native in program.natives)
			natives.set(native.name, native);
	}

	/** The id a lowered body passes the pool for `value`, or null when the pool does not hold it. */
	public function literalId(value:String):Null<Int> {
		var pool = stringPool, id = pool == null ? null : pool.idOf(value);
		if (id != null)
			literalLog.push(value);
		return id;
	}

	/** What the unit cache needs of the string pool to reuse the functions that pass it literals. */
	public function unitLiterals():WasmUnitLiterals
		return {log: literalLog,
			intern: value -> {
				var id = literalId(value);
				if (id == null)
					throw new InternalError('A cached Wasm unit passes a literal the module does not pool: $value');
				return id;
			},
				poolFunction: () -> stringPoolFn};

	/**
	 * The index of runtime function `name`, built with what it calls on the first request (WasmLinearRuntime.define).
	 * The module builder requests the natives the program calls, and lowering and runtime functions request the ones
	 * they call, so the module holds only the runtime it uses. A name the runtime does not define is an error.
	 */
	public function runtimeFunction(name:String):Int {
		var index = functions.get(name);
		if (index != null)
			return index;
		var first = module.functions.length;
		defining++;
		index = WasmLinearRuntime.define(this, name);
		defining--;
		if (index == null)
			throw new InternalError('The wasm32 runtime has no function "$name"');
		functions.set(name, index);
		if (defining == 0)
			noteRuntime(first, module.functions.length);
		return index;
	}

	/** Notes the functions at positions `first` to `end` as the runtime's (`runtimePositions`). */
	public function noteRuntime(first:Int, end:Int):Void
		for (position in first...end)
			if (!runtimePositionNoted.exists(position)) {
				runtimePositionNoted.set(position, true);
				runtimePositions.push(position);
			}
}
