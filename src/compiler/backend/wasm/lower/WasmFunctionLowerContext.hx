package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmFunctionRepresentationContext;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmValuePlacement;
import compiler.backend.wasm.linear.WasmGcRoots.WasmSafepoint;
import compiler.backend.wasm.linear.WasmLinearSafepointAudit;
import compiler.backend.wasm.runtime.WasmRootFrame;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;

/** A function that handles exceptions: the local a handler reads the caught value from, and the module's tag (none in the neutral profile). */
typedef WasmFunctionExceptionState = {
	final exception:Int;
	final tag:Null<Int>;
}

typedef WasmFunctionGcRootState = {
	final frame:Int;
	final top:Int;
	/** Each root value's local. */
	final locals:Map<Int, Int>;
	final plan:WasmRootFrame;
	final size:Int;
}

/** Invocation state that exists only while lowering one Wasm function. */
class WasmFunctionLowerContext {
	public final module:WasmModule;
	public final irFunction:IrFunction;

	/** `irFunction`'s body, which lowering reads. */
	public final body:IrBody;
	public final program:IrProgram;
	public final representation:WasmRepresentationSet;
	public final strings:Map<String, Int>;
	public final tableSlots:Map<String, Int>;
	public final staticDataAddresses:Map<String, Int>;
	public final exceptionTag:Null<Int>;
	public final runtimeNeutral:Bool;
	public final hasHaxeExceptions:Bool;
	public final pendingExceptionFlag:Null<Int>;
	public final pendingExceptionValue:Null<Int>;
	public final rootPoints:Array<WasmSafepoint>;

	public final placement:WasmValuePlacement;
	public final valueLocals:Map<Int, Int>;
	public final locals:Array<WasmLocal>;
	public var exceptionState:Null<WasmFunctionExceptionState>;
	public var gcRootState:Null<WasmFunctionGcRootState>;

	/** What wasm32 checks every emitted call with; null on Wasm GC, whose engine finds the roots. */
	public var safepoints:Null<WasmLinearSafepointAudit>;

	/** The rows the root analysis recorded a safepoint for, by block id and instruction index. */
	public final safepointRows:Map<Int, Map<Int, Bool>> = [];

	/**
	 * The branch depth, from the instruction being lowered, to where an exception it raises goes in the neutral
	 * profile: the handler's `block`, or the pending return when no handler here is active.
	 */
	public var exceptionDepth:Int = 0;

	public function new(module:WasmModule, fn:IrFunction, program:IrProgram, moduleRepresentation:WasmRepresentationSet,
			strings:Map<String, Int>,
			tableSlots:Map<String, Int>,
			staticDataAddresses:Map<String, Int>, exceptionTag:Null<Int>, rootPoints:Array<WasmSafepoint>,
			runtimeNeutral:Bool = false,
			hasHaxeExceptions:Bool = false, ?pendingExceptionFlag:Int, ?pendingExceptionValue:Int) {
		this.module = module;
		this.irFunction = fn;
		body = fn.encodedBody();
		this.program = program;
		this.strings = strings;
		this.tableSlots = tableSlots;
		this.staticDataAddresses = staticDataAddresses;
		this.exceptionTag = exceptionTag;
		this.runtimeNeutral = runtimeNeutral == true;
		this.hasHaxeExceptions = hasHaxeExceptions == true;
		this.pendingExceptionFlag = pendingExceptionFlag;
		this.pendingExceptionValue = pendingExceptionValue;
		this.rootPoints = rootPoints;

		var valuePlacement = new WasmValuePlacement(body, moduleRepresentation.values);
		placement = valuePlacement;
		valueLocals = valuePlacement.values;
		locals = valuePlacement.locals;
		var functionContext:WasmFunctionRepresentationContext = {
			allocateLocal: (type: WasmValueType) -> valuePlacement.allocate(type),
			exceptionTag: exceptionTag,
			body: body
		};
		representation = moduleRepresentation.forFunction(functionContext);
	}
}
