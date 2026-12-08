package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.ir.model.Ir.IrProgram;

/**
 * How a wasm32 module's runtime checks fail: a catchable exception whose value is the failure's message when the program can
 * catch one (in a runtime-neutral module, through the pending-exception globals), else a trap. It is the module's own, made
 * from its context, never shared state.
 */
class WasmLinearFailure {
	final throws:Bool;
	final neutral:Bool;
	final pendingFlag:Null<Int>;
	final pendingValue:Null<Int>;
	final strings:Map<String, Int>;

	function new(throws:Bool, neutral:Bool, pendingFlag:Null<Int>, pendingValue:Null<Int>, strings:Map<String, Int>) {
		this.throws = throws;
		this.neutral = neutral;
		this.pendingFlag = pendingFlag;
		this.pendingValue = pendingValue;
		this.strings = strings;
	}

	/** The failure of the module `context` builds. */
	public static function of(context:WasmLinearContext):WasmLinearFailure
		return new WasmLinearFailure(WasmModuleSupport.hasExceptions(context.program),
			context.options.wasmRuntimeNeutral == true,
			context.pendingExceptionFlag, context.pendingExceptionValue, context.strings);

	/** The failure of a module whose program catches no exception: a trap. */
	public static function trapping():WasmLinearFailure
		return new WasmLinearFailure(false, false, null, null, []);

	/**
	 * The messages the static data of `program`'s module holds for its failures, laid out before any runtime function is built:
	 * none without exceptions, those of the shared checks always, and those of a runtime part when `used` (by native name)
	 * reaches it.
	 */
	public static function messages(program:IrProgram, used:Map<String, Bool>):Array<String> {
		if (!WasmModuleSupport.hasExceptions(program))
			return [];
		var result:Array<WasmRuntimeFailure> = [NullAccess, InvalidCast, IndexOutOfBounds, IteratorExhausted],
			valueArrays = false,
			int64 = false;
		for (native in program.natives) {
			if (StringTools.startsWith(native.name, compiler.ir.passes.values.IrValueLaneRuntime.PRIMITIVE)
				|| (used.exists(native.name) && StringTools.startsWith(native.symbol, "__value_array_")))
				valueArrays = true;
			if (used.exists(native.name) && native.symbol == "__int64_parse")
				int64 = true;
		}
		if (valueArrays)
			result = result.concat(WasmRuntimeFailure.VALUE_ARRAY_FAILURES);
		if (int64)
			result = result.concat([NullInt64Text, InvalidInt64Text]);
		return [for (failure in result)(failure:String)];
	}

	/** Fails a runtime check with `failure` at this point of `builder`'s function. */
	public function emit(builder:WasmFunctionBuilder, failure:WasmRuntimeFailure):Void {
		if (throws) {
			var message = strings.get(failure);
			if (message == null)
				throw new InternalError('The wasm32 failure "$failure" has no message in static data (WasmLinearFailure.messages)');
			if (neutral) {
				var flag = pendingFlag, value = pendingValue;
				if (flag == null || value == null)
					throw new InternalError("Runtime-neutral exception globals were not initialized");
				builder.i32Const(message);
				builder.emit(GlobalSet(value));
				builder.i32Const(1);
				builder.emit(GlobalSet(flag));
				for (result in builder.type.results)
					builder.emitAll(WasmLinearRuntime.zeroWasmResult(result));
				builder.return_();
			} else {
				builder.i32Const(message);
				builder.emit(Throw(0));
			}
		} else
			builder.emit(Unreachable);
	}

	/** `emit` as a function of the builder alone, for `if_`. */
	public function by(failure:WasmRuntimeFailure):WasmFunctionBuilder->Void
		return builder -> emit(builder, failure);
}
