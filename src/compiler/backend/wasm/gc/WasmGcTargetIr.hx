package compiler.backend.wasm.gc;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmValueLayout;
import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.wasm.lower.WasmScalarClosureEscapes;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmValueLaneRuntime;
import compiler.ir.analysis.IrReachability;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.ir.verify.IrVerifier;

/**
 * The target layer of a Wasm GC build: every IR rewrite between the backend's stage lists (`WasmBackend`) and the module, and the
 * decisions the module builder reads from them. Closure escapes, the scalar ABI, field flattening, the lane runtime and scalar
 * replacement all happen here; `WasmGcModuleBuilder` emits `program` (each function from its `bodies` entry) and never rewrites IR.
 */
class WasmGcTargetIr {
	/** The program as the backend gave it, which the patch manifest describes. */
	public final source:IrProgram;

	/** The program the module is planned from: on the scalar ABI, flattened, with the lane runtime linked when it is used. */
	public final program:IrProgram;

	/**
	 * The body each function of `program` is emitted from, at the same index: scalar replacement's, or the function itself when
	 * its receiver throws; null for a function the module does not emit. Only these bodies are scalar-replaced, so the module's
	 * type plan and tables read `program` as flattened.
	 */
	public final bodies:Array<Null<IrFunction>>;

	/** The enum declarations before release builds drop their runtime types. */
	public final enumDeclarations:Array<IrEnum>;

	/** The host-visible exports, and the closure adapter that stands for an export whose closures escape. */
	public final exports:Array<String>;

	public final exportAdapters:Map<String, String>;
	public final scalarAbi:WasmScalarAbi;
	public final preferredEntry:String;
	public final reachable:compiler.core.Symbol.SymbolMap<Bool>;
	public final usedNatives:Map<String, Bool>;
	public final usedCNatives:Map<String, Bool>;

	public function new(source:IrProgram, options:BackendOptions) {
		this.source = source;
		var program = source,
			boundaryExports = WasmModuleSupport.exportedFunctions(program,
				options.exports == null ? [] : options.exports),
			boundaryPlan = new WasmScalarAbi(program, boundaryExports, true),
			exportAdapters:Map<String, String> = [];
		program = WasmScalarClosureEscapes.rewrite(program, boundaryPlan.scalarClosures, boundaryExports,
			exportAdapters);
		// Closure escapes need their explicit logical adapters before the verifier
		// checks that inline values do not cross Dynamic boundaries unadapted.
		IrVerifier.verify(program);
		var exportRoots = [
			for (name in boundaryExports)
				exportAdapters.exists(name) ? exportAdapters.get(name) : name
		];
		var abi = new WasmScalarAbi(program, exportRoots, false, true);
		program = abi.rewrite();
		var fieldLowering = new WasmFlattenValueFields(program, name -> {
			var signature = abi.signatures.get(name);
			return signature != null && signature.throwsReceiver;
		});
		program = fieldLowering.rewrite();
		abi.validate(program);
		enumDeclarations = program.enums;
		if (options.developmentMetadata == false)
			program = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(program);
		var preferredEntry = WasmModuleSupport.hasFunction(program,
			"main") ? "main" : WasmModuleSupport.hasFunction(program, "Main.main") ? "Main.main" : program.entryPoint,
			roots = exportRoots.copy();
		if (WasmModuleSupport.hasFunction(program, "__init"))
			roots.push("__init");
		// The originals a scalar-ABI or place-method clone stands for, and the virtual targets of scalar dispatch, stay alive.
		var reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots), added = true;
		while (added) {
			added = abi.retainOriginals(reachable, roots);
			if (fieldLowering.retainOriginals(reachable, roots))
				added = true;
			if (abi.retainVirtualTargets(program, reachable, roots))
				added = true;
			if (added)
				reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		}
		WasmGcModuleBuilder.validateGcSubset(program, reachable, preferredEntry);
		var usedNatives = IrReachability.natives(program, reachable);
		usedCNatives = WasmGcModuleBuilder.reachableGcCNatives(program, reachable);
		WasmValueLaneRuntime.attach(program, reachable, usedNatives);
		var layout = new WasmValueLayout(program), scratch = new compiler.ir.model.IrPassScratch();
		var scalarObjects = IrObjectTable.of([for (object in program.objects)
			object.name => {
				name:object.name,
					isValue:object.isValue,
					nativeLayout:object.nativeLayout,
					base:object.base,
					interfaces:object.interfaces,
					fields:layout.fields(object.fields),
					methods:object.methods,
					boxedValue:object.boxedValue,
					inlineEnum:object.inlineEnum
			}]);
		bodies = [for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()) || (fn.name == "__entry" && preferredEntry != "__entry"))
				null;
			else {
				var signature = abi.signatures.get(fn.name);
				signature != null && signature.throwsReceiver ? fn : IrScalarReplacement.rewriteBody(fn, scalarObjects,
					scratch, true);
			}
		}];
		this.program = program;
		this.preferredEntry = preferredEntry;
		this.reachable = reachable;
		this.usedNatives = usedNatives;
		this.exportAdapters = exportAdapters;
		exports = boundaryExports;
		scalarAbi = abi;
	}
}
