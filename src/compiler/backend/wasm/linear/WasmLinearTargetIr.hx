package compiler.backend.wasm.linear;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.wasm.WasmNoGcAudit;
import compiler.backend.wasm.WasmTargetCache;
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
import compiler.ir.IrVerifier;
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
		if (checked) {
			if (cache == null)
				IrVerifier.verify(logical);
			else
				cache.verify(logical, WasmTargetCache.declarations(logical), checking, cache.verifiedEscapes);
		}
		var roots = exportRoots(boundaryExports, exportAdapters);
		if (WasmModuleSupport.hasFunction(logical, "__init"))
			roots.push("__init");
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
		if (checked) {
			if (cache == null)
				IrVerifier.verify(logical);
			else
				cache.verify(logical, declarations, checking, cache.verifiedAdapters);
		}
		if (checked) {
			if (cache != null) {
				cache.checkedReplaced.begin(declarations, checking);
				cache.checkedFlattened.begin(declarations, checking);
			}
			var verified = new WasmFlattenValueFields(logical).rewrite(cache?.checkedReplaced, cache?.checkedFlattened);
			verified.objects = valueObjects(logical, values);
			if (cache == null)
				IrVerifier.verify(verified);
			else
				cache.verify(verified, declarations, checking, cache.verifiedFlattened);
		}
		var abi = new WasmScalarAbi(logical, exportRoots(boundaryExports, exportAdapters), false, true, true, values);
		if (cache != null) {
			var key = declarations + WasmTargetCache.plan(abi);
			for (memo in [
				cache.abiBodies,
				cache.abiDirectClones,
				cache.abiMethodClones,
				cache.replaced,
				cache.flattened,
				cache.scalarReplaced,
				cache.validatedAbi
			])
				memo.begin(key, checking);
		}
		var rewritten = abi.rewrite(cache?.abiBodies, cache?.abiDirectClones, cache?.abiMethodClones),
			fields = new WasmFlattenValueFields(rewritten, name -> {
				var id = compiler.core.Symbol.SymbolTable.known(name);
				var signature = id.isNone() ? null : abi.signatures.get(id);
				return signature != null && signature.throwsReceiver;
			}, values), flattened = fields.rewrite(cache?.replaced, cache?.flattened);
		flattened.objects = valueObjects(logical, values);
		var physicalObjects =
			compiler.ir.IrObjectTable.of([for (object in flattened.objects) object.name => object]);
		var scalarScratch = new compiler.ir.IrPassScratch();
		var scalarMemo = cache?.scalarReplaced;
		flattened.functions = [for (fn in flattened.functions)
			scalarMemo?.find(fn) ?? scalarReplace(fn, abi, physicalObjects, scalarScratch, scalarMemo)];
		abi.validate(flattened, cache?.validatedAbi);
		enumDeclarations = logical.enums;
		if (options.developmentMetadata == false) {
			flattened = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(flattened);
			logical = compiler.ir.passes.enums.IrEnumRuntimeTypes.physical(logical);
		}
		runtimeTypeIds = cache != null ? cache.typeIdPlan(flattened, checking) : WasmTypeIdPlan.forProgram(flattened);
		preferredEntry = WasmModuleSupport.mainOf(flattened);
		roots = exportRoots(boundaryExports, exportAdapters);
		if (WasmModuleSupport.hasFunction(flattened, "__init"))
			roots.push("__init");
		var reachable = retainedReachable(flattened, roots, abi, fields, adapters);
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

	static function scalarReplace(fn:compiler.ir.IrFunction, abi:WasmScalarAbi,
			objects:compiler.ir.IrObjectTable, scratch:compiler.ir.IrPassScratch,
			memo:Null<compiler.backend.wasm.WasmFunctionMemo>):compiler.ir.IrFunction {
		var signature = abi.signatures.get(fn.symbol.symbolId()),
			made = signature != null && signature.throwsReceiver
				? fn : compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn, objects, scratch, true);
		return memo == null ? made : memo.keep(fn, made);
	}

	static function exportRoots(exports:Array<String>, adapters:Map<String, String>):Array<String>
		return [for (name in exports) adapters.get(name) ?? name];

	/** The objects with their value fields laid out in place, as the flattened program and the module read them. */
	static function valueObjects(logical:IrProgram, values:WasmValueLayout):Array<compiler.ir.Ir.IrObject>
		return [for (object in logical.objects) compiler.ir.Ir.IrObjectTools.withFields(object,
			values.fields(object.fields))];

	/**
	 * What the module reaches from its roots, with what the target layer's rewrites keep alive: the originals a scalar-ABI or
	 * place-method clone stands for, the virtual targets of scalar dispatch and the closure cast a reachable cast calls.
	 */
	static function retainedReachable(program:IrProgram, roots:Array<String>, abi:WasmScalarAbi,
			fields:WasmFlattenValueFields, adapters:WasmLinearClosureAdapters):compiler.core.Symbol.SymbolMap<Bool> {
		var preferredEntry = WasmModuleSupport.mainOf(program),
			reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		var plannedFunctions:Map<String, Bool> = [],
			rootSet:Map<String, Bool> = [];
		for (fn in program.functions)
			plannedFunctions.set(fn.name, true);
		var changed = true;
		while (changed) {
			changed = abi.retainOriginals(reachable, roots);
			if (fields.retainOriginals(reachable, roots))
				changed = true;
			if (abi.retainVirtualTargets(program, reachable, roots))
				changed = true;
			for (root in roots)
				rootSet.set(root, true);
			for (fn in program.functions)
				if (reachable.exists(fn.symbol.symbolId())) {
					var body = fn.encodedBody();
					for (row in body.rows())
						if (body.opcode(row) == IrOpcode.SafeCast) {
							var type = body.valueType(body.output(row));
							if (type.match(Function(_, _))) {
								var name = adapters.castName(type);
								if (plannedFunctions.exists(name) && !rootSet.exists(name)) {
									roots.push(name);
									rootSet.set(name, true);
									changed = true;
								}
							}
						}
				}
			if (changed)
				reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		}
		return reachable;
	}
}
