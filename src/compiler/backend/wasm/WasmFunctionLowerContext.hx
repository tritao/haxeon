package compiler.backend.wasm;

import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmRepresentation.WasmFunctionRepresentationContext;
import compiler.backend.wasm.WasmRepresentation.WasmRepresentationSet;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.gc.WasmGcRoots.WasmSafepoint;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;

typedef WasmFunctionArrayTemps = {
	final len:Int;
	final capacity:Int;
	final data:Int;
	final required:Int;
}

/** A function that handles exceptions: the local a handler reads the caught value from, and the module's tag (none in the neutral profile). */
typedef WasmFunctionExceptionState = {
	final exception:Int;
	final tag:Null<Int>;
}

typedef WasmFunctionGcRootState = {
	final frame:Int;
	final top:Int;
	final frameTop:Int;
	final slots:Array<Int>;
	final slotByValue:Map<Int, Int>;
	final live:Map<Int, Map<Int, Array<Int>>>;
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
	public final arrayTemps:WasmFunctionArrayTemps;
	public var exceptionState:Null<WasmFunctionExceptionState>;
	public var gcRootState:Null<WasmFunctionGcRootState>;
	/**
	 * The branch depth, from the instruction being lowered, to where an exception it raises goes in the neutral
	 * profile: the handler's `block`, or the pending return when no handler here is active.
	 */
	public var exceptionDepth:Int = 0;

	public function new(module:WasmModule, fn:IrFunction, program:IrProgram, moduleRepresentation:WasmRepresentationSet,
			tableSlots:Map<String, Int>,
			staticDataAddresses:Map<String, Int>, exceptionTag:Null<Int>, rootPoints:Array<WasmSafepoint>,
			?runtimeNeutral:Bool = false,
			?hasHaxeExceptions:Bool = false, ?pendingExceptionFlag:Null<Int>, ?pendingExceptionValue:Null<Int>) {
		this.module = module;
		this.irFunction = fn;
		body = fn.encodedBody();
		this.program = program;
		this.tableSlots = tableSlots;
		this.staticDataAddresses = staticDataAddresses;
		this.exceptionTag = exceptionTag;
		this.runtimeNeutral = runtimeNeutral;
		this.hasHaxeExceptions = hasHaxeExceptions;
		this.pendingExceptionFlag = pendingExceptionFlag;
		this.pendingExceptionValue = pendingExceptionValue;
		this.rootPoints = rootPoints;

		placement = new WasmValuePlacement(body, moduleRepresentation.values);
		valueLocals = placement.values;
		locals = placement.locals;
		var functionContext:WasmFunctionRepresentationContext = {
			allocateLocal: (type: WasmValueType) -> placement.allocate(type),
			exceptionTag: exceptionTag,
			body: body
		};
		representation = moduleRepresentation.forFunction(functionContext);
		arrayTemps = {
			len: placement.allocate(I32),
			capacity: placement.allocate(I32),
			data: placement.allocate(I32),
			required: placement.allocate(I32)
		};
	}
}
