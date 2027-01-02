package compiler.backend.wasm.linear;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmNoGcAudit;
import compiler.backend.wasm.WasmTargetCache;
import compiler.backend.wasm.WasmTargetIrSupport;
import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmValueLayout;
import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.wasm.lower.WasmScalarClosureEscapes;
import compiler.backend.wasm.runtime.WasmDynamicCalls;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.backend.wasm.runtime.WasmValueLaneRuntime;
import compiler.core.SourceAnchor.SourceAnchors;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.analysis.IrReachability;

/**
 * The target layer of a Linear32 build: every IR rewrite between the backend's stage lists (`WasmBackend`) and the module, and
 * the decisions the module builder reads from them. Closure escapes and adapters, the scalar ABI, field flattening, scalar
 * replacement and the lane runtime all happen here; `WasmLinearModuleBuilder` emits `program` and never rewrites IR.
 */
class WasmLinearTargetIr {
	/** The program the module is emitted from: flattened, on the scalar ABI, with the lane runtime linked when it is used. */
	public final program:IrProgram;

	/** The program before flattening and the scalar ABI, whose value layouts the module's memory layout reads. */
	public final logical:IrProgram;

	/** The enum declarations before release builds drop their runtime types. */
	public final enumDeclarations:Array<IrEnum>;

	/** The host-visible exports, and the closure adapter that stands for an export whose closures escape. */
	public final exports:Array<String>;

	public final exportAdapters:Map<String, String>;
	public final closureAdapters:WasmLinearClosureAdapters;
	public final scalarAbi:WasmScalarAbi;
	public final fieldLowering:WasmFlattenValueFields;

	/** Runtime type identities, planned before the lane runtime links in. */
	public final runtimeTypeIds:WasmTypeIdPlan;

	public final preferredEntry:String;
	public final reachable:compiler.core.Symbol.SymbolMap<Bool>;
	public final usedNatives:Map<String, Bool>;
	public final usedCNatives:compiler.core.Symbol.SymbolMap<Bool>;

	/** `audited` are the sources the build's `@:noGc` functions are audited against (`WasmNoGcAudit`); null for no audit. */
	public function new(source:IrProgram, options:BackendOptions, ?audited:SourceAnchors,
			?cache:WasmTargetCache) {
		var logical = new IrProgram(source.entryPoint);
		logical.functions = source.functions.copy();
		logical.objects = source.objects.copy();
		logical.natives = source.natives.copy();
		logical.cNatives = source.cNatives;
		logical.interfaces = source.interfaces;
		logical.enums = source.enums;
		logical.staticFields = source.staticFields;
		logical.keepFacts(source);
		var checked = WasmModuleSupport.checksTargetIr(options), checking = options.checkReuse == true;
		var boundaryExports = WasmModuleSupport.exportedFunctions(logical,
			options.exports == null ? [] : options.exports),
			boundaryPlan = new WasmScalarAbi(logical, boundaryExports, true),
			exportAdapters:Map<String, String> = [];
		logical = WasmScalarClosureEscapes.rewrite(logical, boundaryPlan.scalarClosures,
			boundaryExports, exportAdapters, null, cache, checking);
		// Keep the inline-value Dynamic-boundary invariant while verifying the
		// explicit closure adapters generated for this target.
		if (checked)
			WasmTargetIrSupport.verify(logical, cache, cache == null ? "" : WasmTargetCache.declarations(logical),
				checking, cache?.verifiedEscapes);
		var roots = WasmTargetIrSupport.entryRoots(logical, boundaryExports, exportAdapters);
		var entry = WasmModuleSupport.mainOf(logical);
		var originalCount = logical.functions.length,
			adapters = WasmLinearClosureAdapters.generate(logical, boundaryPlan.scalarClosures, entry, roots),
			existing = logical.functions.slice(0, originalCount),
			generated = logical.functions.slice(originalCount);
		generated = compiler.ir.passes.values.IrValueInterfaceBoxes.rewrite(generated, logical.objects,
			logical.interfaces, logical.createdClasses, existing);
		generated = compiler.ir.passes.objects.IrCheckedDynamicCasts.rewrite(generated, logical.objects,
			logical.natives, true, existing);
		logical.functions = existing.concat(generated);
		while (true) {
			var missing = WasmDynamicCalls.missingVarargsAdapters(logical.functions, logical.enums);
			if (missing.length == 0)
				break;
			logical.functions = logical.functions.concat(missing);
		}
		// Interface/cast adapters may have been generated after the initial
		// signature rewrite. Keep their checked closure casts on the target ABI too.
		adapters.rewriteSignatureChecks();
		compiler.ir.passes.enums.IrEnumTagLowering.escapes(logical);
		if (!logical.natives.any(n -> n.name == "__std_is_of_type") && generated.length > 0)
			logical.natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		// The flatten is checked on its own, before the scalar ABI: what the ABI makes (its result fields) is not IR the verifier
		// reads, and `abi.validate` checks it instead. That flatten, the ABI and the module's layout each read `logical`, and
		// none may edit what another reads.
		logical.freezeBodies();
		var values = cache != null ? cache.valueLayout(logical, checking) : new WasmValueLayout(logical),
			declarations = cache == null ? "" : WasmTargetCache.declarations(logical);
		if (checked)
			WasmTargetIrSupport.verify(logical, cache, declarations, checking, cache?.verifiedAdapters);
		if (checked) {
			if (cache != null) {
				cache.checkedReplaced.begin(declarations, checking);
				cache.checkedFlattened.begin(declarations, checking);
			}
			var verified = new WasmFlattenValueFields(logical).rewrite(cache?.checkedReplaced, cache?.checkedFlattened);
			verified.objects = WasmTargetIrSupport.valueObjects(logical, values);
			WasmTargetIrSupport.verify(verified, cache, declarations, checking, cache?.verifiedFlattened);
		}
		var abi = new WasmScalarAbi(logical, WasmTargetIrSupport.exportRoots(boundaryExports, exportAdapters), false,
			true, true, values);
		if (cache != null)
			WasmTargetIrSupport.beginAbiMemos(cache, declarations + WasmTargetCache.plan(abi), checking, true);
		var rewritten = abi.rewrite(cache?.abiBodies, cache?.abiDirectClones, cache?.abiMethodClones),
			fields = new WasmFlattenValueFields(rewritten, WasmTargetIrSupport.throwsReceiverPredicate(abi), values),
			flattened = fields.rewrite(cache?.replaced, cache?.flattened);
		flattened.objects = WasmTargetIrSupport.valueObjects(logical, values);
		var physicalObjects = WasmTargetIrSupport.objectTable(flattened.objects);
		var scalarScratch = new IrPassScratch();
		var scalarMemo = cache?.scalarReplaced;
		flattened.functions = [
			for (fn in flattened.functions)
				WasmTargetIrSupport.scalarReplace(fn, abi, physicalObjects, scalarScratch, scalarMemo)
		];
		abi.validate(flattened, cache?.validatedAbi);
		enumDeclarations = logical.enums;
		if (options.developmentMetadata == false) {
			flattened = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(flattened);
			logical = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(logical);
		}
		runtimeTypeIds = cache != null ? cache.typeIdPlan(flattened, checking) : WasmTypeIdPlan.forProgram(flattened);
		preferredEntry = WasmModuleSupport.mainOf(flattened);
		roots = WasmTargetIrSupport.entryRoots(flattened, boundaryExports, exportAdapters);
		var reachable = retainedReachable(flattened, preferredEntry, roots, abi, fields, adapters);
		usedCNatives = WasmModuleSupport.reachableCNatives(flattened, reachable);
		usedNatives = IrReachability.natives(flattened, reachable);
		WasmValueLaneRuntime.attach(flattened, reachable, usedNatives);
		if (audited != null)
			WasmNoGcAudit.run(flattened, abi, physicalObjects, reachable, fn -> fn, audited);
		program = flattened;
		this.logical = logical;
		this.reachable = reachable;
		exports = boundaryExports;
		this.exportAdapters = exportAdapters;
		closureAdapters = adapters;
		scalarAbi = abi;
		fieldLowering = fields;
	}

	/**
	 * What the module reaches from its roots, with what the target layer's rewrites keep alive: the originals a scalar-ABI or
	 * place-method clone stands for, the virtual targets of scalar dispatch and the closure cast a reachable cast calls.
	 */
	static function retainedReachable(program:IrProgram, preferredEntry:String, roots:Array<String>,
			abi:WasmScalarAbi, fields:WasmFlattenValueFields,
			adapters:WasmLinearClosureAdapters):compiler.core.Symbol.SymbolMap<Bool> {
		var plannedFunctions:Map<String, Bool> = [for (fn in program.functions) fn.name => true],
			rootSet:Map<String, Bool> = [];
		return WasmTargetIrSupport.retainedReachable(program, preferredEntry, roots, abi, fields,
			(prog, reachable, currentRoots) -> {
				var added = false;
				for (root in currentRoots)
					rootSet.set(root, true);
				for (fn in prog.functions)
					if (reachable.exists(fn.symbol.symbolId())) {
						var body = fn.encodedBody();
						for (row in body.rows())
							if (body.opcode(row) == IrOpcode.SafeCast) {
								var type = body.valueType(body.output(row));
								if (type.match(Function(_, _))) {
									var name = adapters.castName(type);
									if (plannedFunctions.exists(name) && !rootSet.exists(name)) {
										currentRoots.push(name);
										rootSet.set(name, true);
										added = true;
									}
								}
							}
					}
				added;
			});
	}
}
