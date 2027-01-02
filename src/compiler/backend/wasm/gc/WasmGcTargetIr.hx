package compiler.backend.wasm.gc;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmNoGcAudit;
import compiler.backend.wasm.WasmTargetCache;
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
import compiler.ir.IrObjectTable;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrReachability;
import compiler.ir.passes.scalars.IrScalarReplacement;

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
		if (WasmModuleSupport.checksTargetIr(options)) {
			if (cache == null)
				IrVerifier.verify(program);
			else
				cache.verify(program, declarations, checking, cache.verifiedEscapes);
		}
		var exportRoots:Array<String> = [
			for (name in boundaryExports)
				exportAdapters.get(name) ?? name
		];
		var postEscapeValues = cache == null ? null : cache.valueLayout(program, checking);
		var abi = new WasmScalarAbi(program, exportRoots, false, true, true, postEscapeValues);
		var planKey = cache == null ? "" : declarations + WasmTargetCache.plan(abi);
		if (cache != null) {
			for (memo in [
				cache.abiBodies,
				cache.abiDirectClones,
				cache.abiMethodClones,
				cache.replaced,
				cache.flattened,
				cache.validatedAbi
			])
				memo.begin(planKey, checking);
		}
		program = abi.rewrite(cache?.abiBodies, cache?.abiDirectClones, cache?.abiMethodClones);
		var fieldLowering = new WasmFlattenValueFields(program, name -> {
			var id = compiler.core.Symbol.SymbolTable.known(name);
			var signature = id.isNone() ? null : abi.signatures.get(id);
			return signature != null && signature.throwsReceiver;
		}, postEscapeValues);
		program = fieldLowering.rewrite(cache?.replaced, cache?.flattened);
		abi.validate(program, cache?.validatedAbi);
		enumDeclarations = program.enums;
		if (options.developmentMetadata == false)
			program = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(program);
		var preferredEntry = WasmModuleSupport.mainOf(program),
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
		var usedNatives = IrReachability.natives(program, reachable);
		usedCNatives = WasmGcModuleBuilder.reachableGcCNatives(program, reachable);
		WasmGcModuleBuilder.validateGcSubset(program, reachable, preferredEntry, usedNatives, usedCNatives, cache,
			checking);
		WasmValueLaneRuntime.attach(program, reachable, usedNatives);
		var scalarKey = planKey + (options.developmentMetadata == false ? ":rel" : ":dev");
		var scalarObjects = cache != null
			? cache.scalarObjects(program, scalarKey, checking)
			: {var layout = new WasmValueLayout(program);
		IrObjectTable.of([for (object in program.objects)
			object.name => compiler.ir.Ir.IrObjectTools.withFields(object, layout.fields(object.fields))]);
		};
		var scratch:Null<compiler.ir.IrPassScratch> = null;
		var scalarMemo = cache == null ? null : cache.scalarReplaced;
		if (scalarMemo != null)
			scalarMemo.begin(scalarKey, checking);
		function scalarReplace(fn:IrFunction):IrFunction {
			var memo = scalarMemo;
			var known = memo == null ? null : memo.find(fn);
			if (known != null)
				return known;
			var signature = abi.signatures.get(fn.symbol.symbolId());
			if (signature != null && signature.throwsReceiver)
				return memo == null ? fn : memo.keep(fn, fn);
			var passScratch = scratch;
			if (passScratch == null)
				scratch = passScratch = new compiler.ir.IrPassScratch();
			var made = IrScalarReplacement.rewriteBody(fn, scalarObjects, passScratch, true);
			return memo == null ? made : memo.keep(fn, made);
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
