package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.StdlibNames;

/**
 * How a wasm32 module's runtime checks fail: a call of `std.RuntimeError.raise` with the failure's kind when the program can
 * throw (ADR 0033), which throws, or in a runtime-neutral module sets the pending exception for the function to return; else
 * a trap. It is the module's own, made from its context, never shared state.
 */
@:nullSafety(Strict)
class WasmLinearFailure {
	final raise:Null<Int>;
	final neutral:Bool;

	function new(raise:Null<Int>, neutral:Bool) {
		this.raise = raise;
		this.neutral = neutral;
	}

	/** The failure of the module `context` builds, whose program functions are declared before its runtime. */
	public static function of(context:WasmLinearContext):WasmLinearFailure
		return new WasmLinearFailure(context.functions.get(StdlibNames.RUNTIME_ERROR_RAISE),
			context.options.wasmRuntimeNeutral == true);

	/** The failure of a module whose program catches no exception: a trap. */
	public static function trapping():WasmLinearFailure
		return new WasmLinearFailure(null, false);

	/** Fails a runtime check with `failure` at this point of `builder`'s function. */
	public function emit(builder:WasmFunctionBuilder, failure:WasmRuntimeFailure):Void
		builder.emitAll(instructions(failure, builder.type.results));

	/** The instructions that fail a runtime check with `failure` in a function whose results are `results`. */
	public function instructions(failure:WasmRuntimeFailure, results:Array<WasmValueType>):Array<WasmInstruction> {
		var raised = raiseCall(failure);
		if (raised == null)
			return [Unreachable];
		var body:Array<WasmInstruction> = raised;
		if (!neutral)
			return body.concat([Unreachable]);
		for (result in results)
			body = body.concat(WasmLinearRuntime.zeroWasmResult(result));
		body.push(Return);
		return body;
	}

	/** The call of `raise` with `failure`'s kind and no message, which throws; null in a module that cannot throw. */
	public function raiseCall(failure:WasmRuntimeFailure):Null<Array<WasmInstruction>> {
		var raise = raise;
		return raise == null ? null : [I32Const(failure.kind()), I32Const(0), Call(raise)];
	}

	/** `emit` as a function of the builder alone, for `if_`. */
	public function by(failure:WasmRuntimeFailure):WasmFunctionBuilder->Void
		return builder -> emit(builder, failure);
}
