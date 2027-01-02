package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmRuntimeSupport;
import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;

/** Shared static-table lookup emitters for Linear32 runtime helpers (GC trace, `__std_string`, dynamic arrays). */
class WasmLinearTables {
	/**
	 * Emits an `O(1)` lookup in a dense `u32` table indexed by `typeId - CLASS_BASE`.
	 * Invokes `onFound(valueLocal)` when `typeId` is in range and the entry is non-zero.
	 */
	public static function emitDenseClassLookup(builder:WasmFunctionBuilder, typeId:WasmLocalRef, table:Int, count:Int,
			scratch:WasmLocalRef, onFound:(WasmLocalRef) -> Void):Void {
		if (count <= 0)
			return;
		builder.localGet(typeId);
		builder.i32Const(WasmTypeIdPlan.CLASS_BASE);
		builder.i32Sub();
		builder.localTee(scratch);
		builder.i32Const(count);
		builder.emit(I32LtU);
		builder.if_(builder -> {
			builder.i32Const(table);
			builder.localGet(scratch);
			builder.i32Const(2);
			builder.emit(I32Shl);
			builder.i32Add();
			builder.emit(I32Load(0));
			builder.localTee(scratch);
			builder.if_(builder -> onFound(scratch));
		});
	}

	/**
	 * Emits a signed-`i32` binary search over a sorted `(i32 key, u32 value)` 8-byte-entry table.
	 * Invokes `onFound(rowLocal)` on a match (`rowLocal + 4` holds the associated `u32` value) and exits the search.
	 */
	public static function emitSortedPairLookup(builder:WasmFunctionBuilder, target:WasmLocalRef, table:Int, count:Int,
			low:WasmLocalRef, high:WasmLocalRef, mid:WasmLocalRef, row:WasmLocalRef, key:WasmLocalRef,
			onFound:(WasmLocalRef) -> Void):Void {
		if (count <= 0)
			return;
		var matchStart = builder.body.length;
		onFound(row);
		var onMatch = builder.body.splice(matchStart, builder.body.length - matchStart);
		onMatch.push(Br(2));
		builder.emitAll(WasmRuntimeSupport.emitBinarySearchLoop(target, low, high, mid, key, count, [
			LocalGet(mid),
			I32Const(3),
			I32Shl,
			I32Const(table),
			I32Add,
			LocalTee(row),
			I32Load(0)
		], onMatch));
	}
}
