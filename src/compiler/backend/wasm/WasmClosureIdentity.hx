package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.InternalError;

/**
 * A closure's identity on both Wasm backends: the closure it was made as, through any cast. A cast to another signature wraps a
 * closure in an adapter (a bound closure whose receiver is the original), so a closure and its views are different objects;
 * HashLink compares them as one, so equality and further casts unwrap an adapter to its original first.
 *
 * An adapter is recognized by its table slot. Every adapter function's name starts with one of `ADAPTER_PREFIXES`, and table
 * slots are numbered in name order (`WasmModuleSupport.buildTableSlots`), so each prefix's slots are one contiguous run.
 */
class WasmClosureIdentity {
	/** The generated function from a value (any closure or other value) to its identity: itself, or an adapter's original. */
	public static inline final FUNCTION = "__haxeon_closure_identity";

	static final ADAPTER_PREFIXES = [
		WasmClosureAdapterSupport.ADAPTER_PREFIX,
		compiler.backend.wasm.runtime.WasmDynamicCalls.VARARGS_ADAPTER_PREFIX
	];

	/** The runs of table slots that hold adapters, as first slot and count; empty when no closure is ever adapted. */
	public static function adapterSlots(tableSlots:Map<String, Int>):Array<{first:Int, count:Int}> {
		var runs = [];
		for (prefix in ADAPTER_PREFIXES) {
			var first = -1, last = -1, count = 0;
			for (name => slot in tableSlots)
				if (StringTools.startsWith(name, prefix)) {
					if (first < 0 || slot < first)
						first = slot;
					if (slot > last)
						last = slot;
					count++;
				}
			if (count == 0)
				continue;
			if (last - first + 1 != count)
				throw new InternalError('Wasm closure adapters named $prefix* do not hold one run of table slots');
			runs.push({first: first, count: count});
		}
		return runs;
	}

	/**
	 * Instructions that leave whether a closure's slot word is an adapter's: `slotWord` pushes it, as the slot times `scale`
	 * (the Wasm GC closure keeps a static flag in the low bit of twice the slot; a Wasm32 one keeps the slot).
	 */
	public static function isAdapterSlot(runs:Array<{first:Int, count:Int}>, slotWord:Array<WasmInstruction>,
			scale:Int):Array<WasmInstruction> {
		var test:Array<WasmInstruction> = [];
		for (index in 0...runs.length) {
			test = test.concat(slotWord).concat([
				I32Const(runs[index].first * scale),
				I32Sub,
				I32Const(runs[index].count * scale),
				I32LtU
			]);
			if (index > 0)
				test.push(I32Or);
		}
		return test;
	}
}
