package compiler.backend.wasm.gc;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmNoGcAudit;
import compiler.backend.wasm.WasmTargetCache;
import compiler.backend.wasm.WasmTargetIrSupport;
import compiler.backend.wasm.WasmValueLayout;
import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.wasm.lower.WasmScalarClosureEscapes;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmValueLaneRuntime;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.IrPassScratch;
import compiler.ir.analysis.IrReachability;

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
	public final usedCNatives:compiler.core.Symbol.SymbolMap<Bool>;

	/** `audited` are the sources the build's `@:noGc` functions are audited against (`WasmNoGcAudit`); null for no audit. */
	public function new(source:IrProgram, options:BackendOptions, ?audited:SourceAnchors, ?cache:WasmTargetCache) {
		this.source = source;
		var program = source,
			checking = options.checkReuse == true,
			boundaryExports = WasmModuleSupport.exportedFunctions(program,
				options.exports == null ? [] : options.exports),
			cachedValues = cache == null ? null : cache.valueLayout(program, checking),
			boundaryPlan = new WasmScalarAbi(program, boundaryExports, true, false, true, cachedValues),
			exportAdapters:Map<String, String> = [];
		program = WasmScalarClosureEscapes.rewrite(program, boundaryPlan.scalarClosures, boundaryExports,
			exportAdapters, WasmGcClosureAdapters.argumentConversions(program), cache, checking);
		program.freezeBodies();
		var declarations = cache == null ? "" : WasmTargetCache.declarations(program);
		// Closure escapes need their explicit logical adapters before the verifier
		// checks that inline values do not cross Dynamic boundaries unadapted.
		if (WasmModuleSupport.checksTargetIr(options))
			WasmTargetIrSupport.verify(program, cache, declarations, checking, cache?.verifiedEscapes);
		var exportRoots = WasmTargetIrSupport.exportRoots(boundaryExports, exportAdapters);
		var postEscapeValues = cache == null ? null : cache.valueLayout(program, checking);
		var abi = new WasmScalarAbi(program, exportRoots, false, true, true, postEscapeValues);
		var planKey = cache == null ? "" : declarations + WasmTargetCache.plan(abi);
		if (cache != null)
			WasmTargetIrSupport.beginAbiMemos(cache, planKey, checking, false);
		program = abi.rewrite(cache?.abiBodies, cache?.abiDirectClones, cache?.abiMethodClones);
		var fieldLowering = new WasmFlattenValueFields(program, WasmTargetIrSupport.throwsReceiverPredicate(abi),
			postEscapeValues);
		program = fieldLowering.rewrite(cache?.replaced, cache?.flattened);
		abi.validate(program, cache?.validatedAbi);
		enumDeclarations = program.enums;
		if (options.developmentMetadata == false)
			program = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(program);
		var preferredEntry = WasmModuleSupport.mainOf(program),
			roots = WasmTargetIrSupport.entryRoots(program, boundaryExports, exportAdapters),
			reachable = WasmTargetIrSupport.retainedReachable(program, preferredEntry, roots, abi, fieldLowering),
			usedNatives = IrReachability.natives(program, reachable);
		usedCNatives = WasmGcModuleBuilder.reachableGcCNatives(program, reachable);
		WasmGcModuleBuilder.validateGcSubset(program, reachable, preferredEntry, usedNatives, usedCNatives, cache,
			checking);
		WasmValueLaneRuntime.attach(program, reachable, usedNatives);
		var scalarKey = planKey + (options.developmentMetadata == false ? ":rel" : ":dev");
		var scalarObjects = cache != null
			? cache.scalarObjects(program, scalarKey, checking)
			: WasmTargetIrSupport.objectTable(WasmTargetIrSupport.valueObjects(program, new WasmValueLayout(program)));
		var scratch:Null<IrPassScratch> = null;
		var scalarMemo = cache == null ? null : cache.scalarReplaced;
		if (scalarMemo != null)
			scalarMemo.begin(scalarKey, checking);
		function scalarReplace(fn:IrFunction):IrFunction {
			var passScratch = scratch;
			if (passScratch == null)
				scratch = passScratch = new IrPassScratch();
			return WasmTargetIrSupport.scalarReplace(fn, abi, scalarObjects, passScratch, scalarMemo);
		}
		var emittedBySymbol:Null<SymbolMap<IrFunction>> = audited == null ? null : new SymbolMap<IrFunction>();
		bodies = [for (fn in program.functions) {
			if (!reachable.exists(fn.symbol.symbolId()) || (fn.name == "__entry" && preferredEntry != "__entry"))
				null;
			else {
				var out = scalarReplace(fn);
				if (emittedBySymbol != null)
					emittedBySymbol.set(fn.symbol.symbolId(), out);
				out;
			}
		}];
		if (audited != null) {
			var lookup = emittedBySymbol;
			WasmNoGcAudit.run(program, abi, scalarObjects, reachable, fn -> {
				var map = lookup, found = map == null ? null : map.get(fn.symbol.symbolId());
				return found != null ? found : scalarReplace(fn);
			}, audited);
		}
		this.program = program;
		this.preferredEntry = preferredEntry;
		this.reachable = reachable;
		this.usedNatives = usedNatives;
		this.exportAdapters = exportAdapters;
		exports = boundaryExports;
		scalarAbi = abi;
	}
}
