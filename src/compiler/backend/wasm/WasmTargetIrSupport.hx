package compiler.backend.wasm;

import compiler.backend.wasm.lower.WasmFlattenValueFields;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectTools;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrPassScratch;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrReachability;
import compiler.ir.passes.scalars.IrScalarReplacement;

/**
 * Shared target-IR pipeline helpers for Wasm32 (`linear/WasmLinearTargetIr.hx`) and Wasm GC (`gc/WasmGcTargetIr.hx`).
 */
class WasmTargetIrSupport {
	/** Resolves host-visible export names through any closure-escape adapters generated for them. */
	public static function exportRoots(exports:Array<String>, adapters:Map<String, String>):Array<String>
		return [for (name in exports) adapters.get(name) ?? name];

	/** Builds reachability roots from adapted exports plus `__init` when the program defines one. */
	public static function entryRoots(program:IrProgram, exports:Array<String>,
			adapters:Map<String, String>):Array<String> {
		var roots = exportRoots(exports, adapters);
		if (WasmModuleSupport.hasFunction(program, "__init"))
			roots.push("__init");
		return roots;
	}

	/** Verifies `program`, reusing `memo` on warm builds when a target cache is active. */
	public static function verify(program:IrProgram, cache:Null<WasmTargetCache>, declarations:String, checking:Bool,
			memo:Null<WasmFunctionMemo>):Void {
		if (cache == null || memo == null)
			IrVerifier.verify(program);
		else
			cache.verify(program, declarations, checking, memo);
	}

	/** Predicate identifying functions whose scalar-ABI signature returns receiver state on exception. */
	public static function throwsReceiverPredicate(abi:WasmScalarAbi):(String) -> Bool
		return name -> {
			var id = SymbolTable.known(name);
			var signature = id.isNone() ? null : abi.signatures.get(id);
			return signature != null && signature.throwsReceiver;
		};

	/** Starts a new warm-build generation on the scalar-ABI and flattening memos keyed by `key`. */
	public static function beginAbiMemos(cache:WasmTargetCache, key:String, checking:Bool,
			includeScalarReplaced:Bool):Void {
		cache.abiBodies.begin(key, checking);
		cache.abiDirectClones.begin(key, checking);
		cache.abiMethodClones.begin(key, checking);
		cache.replaced.begin(key, checking);
		cache.flattened.begin(key, checking);
		if (includeScalarReplaced)
			cache.scalarReplaced.begin(key, checking);
		cache.validatedAbi.begin(key, checking);
	}

	/** Objects with their inline value fields laid out in place, as flattened IR and scalar replacement read them. */
	public static function valueObjects(program:IrProgram, values:WasmValueLayout):Array<IrObject>
		return [
			for (object in program.objects)
				IrObjectTools.withFields(object, values.fields(object.fields))
		];

	/** Builds an `IrObjectTable` over `objects` keyed by object name. */
	public static function objectTable(objects:Array<IrObject>):IrObjectTable
		return IrObjectTable.of([for (object in objects) object.name => object]);

	/** Runs `IrScalarReplacement` on `fn` unless its scalar-ABI signature returns receiver state on throw, memoizing when `memo` is non-null. */
	public static function scalarReplace(fn:IrFunction, abi:WasmScalarAbi, objects:IrObjectTable,
			scratch:IrPassScratch, memo:Null<WasmFunctionMemo>):IrFunction {
		var known = memo == null ? null : memo.find(fn);
		if (known != null)
			return known;
		var signature = abi.signatures.get(fn.symbol.symbolId()),
			made = signature != null && signature.throwsReceiver
				? fn : IrScalarReplacement.rewriteBody(fn, objects, scratch, true);
		return memo == null ? made : memo.keep(fn, made);
	}

	/**
	 * Fixed-point reachability from `preferredEntry` and `roots`, retaining the originals that scalar-ABI and
	 * field-flattening clones stand for, virtual targets of scalar dispatch, and any target-specific roots added by
	 * `retainExtra`.
	 */
	public static function retainedReachable(program:IrProgram, preferredEntry:String, roots:Array<String>,
			abi:WasmScalarAbi, fields:WasmFlattenValueFields,
			?retainExtra:(IrProgram, SymbolMap<Bool>, Array<String>) -> Bool):SymbolMap<Bool> {
		var reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots),
			changed = true;
		while (changed) {
			changed = abi.retainOriginals(reachable, roots);
			if (fields.retainOriginals(reachable, roots))
				changed = true;
			if (abi.retainVirtualTargets(program, reachable, roots))
				changed = true;
			if (retainExtra != null && retainExtra(program, reachable, roots))
				changed = true;
			if (changed)
				reachable = IrReachability.withGeneratedRuntimeRoots(program, preferredEntry, roots);
		}
		return reachable;
	}
}
