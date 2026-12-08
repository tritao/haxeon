package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmRuntimeFailure;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.IrArrayNatives;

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
		var result:Array<String> = [NullAccess, InvalidCast, IndexOutOfBounds, IteratorExhausted];
		function add(failures:Array<WasmRuntimeFailure>):Void
			for (failure in failures)
				if (!result.contains(failure))
					result.push(failure);
		for (native in program.natives) {
			if (StringTools.startsWith(native.name, compiler.ir.passes.values.IrValueLaneRuntime.PRIMITIVE))
				add(WasmRuntimeFailure.VALUE_ARRAY_FAILURES);
			if (used.exists(native.name))
				add(failuresOf(native.symbol));
		}
		return result;
	}

	/** The failures the runtime function for the native `symbol` raises, beyond those every module has. */
	static function failuresOf(symbol:String):Array<WasmRuntimeFailure> {
		if (StringTools.startsWith(symbol, "__value_array_"))
			return WasmRuntimeFailure.VALUE_ARRAY_FAILURES;
		var array = IrArrayNatives.parse(symbol);
		if (array != null)
			return switch array.operation {
				case "pop": [EmptyPop];
				case "shift": [EmptyShift];
				case "resize": [NegativeResize];
				default: [];
			};
		return switch symbol {
			case "__int64_parse": [NullInt64Text, InvalidInt64Text];
			case "__runtime_ascii_string": [NegativeByteLength];
			case "__runtime_set_ascii", "__bytes_view", "__bytes_sub", "structSlice", "__bytes_set_utf8",
				"__bytes_get_string":
				[BytesOutOfBounds];
			case "structSetRoots", "structSetUtf8": [InvalidRootStorage];
			default: [];
		};
	}

	/** Fails a runtime check with `failure` at this point of `builder`'s function. */
	public function emit(builder:WasmFunctionBuilder, failure:WasmRuntimeFailure):Void
		builder.emitAll(instructions(failure, builder.type.results));

	/** The instructions that fail a runtime check with `failure` in a function whose results are `results`. */
	public function instructions(failure:WasmRuntimeFailure, results:Array<WasmValueType>):Array<WasmInstruction> {
		if (!throws)
			return [Unreachable];
		var message = strings.get(failure);
		if (message == null)
			throw new InternalError('The wasm32 failure "$failure" has no message in static data (WasmLinearFailure.messages)');
		if (!neutral)
			return [I32Const(message), Throw(0)];
		var flag = pendingFlag, value = pendingValue;
		if (flag == null || value == null)
			throw new InternalError("Runtime-neutral exception globals were not initialized");
		var body:Array<WasmInstruction> = [I32Const(message), GlobalSet(value), I32Const(1), GlobalSet(flag)];
		for (result in results)
			body = body.concat(WasmLinearRuntime.zeroWasmResult(result));
		body.push(Return);
		return body;
	}

	/** `emit` as a function of the builder alone, for `if_`. */
	public function by(failure:WasmRuntimeFailure):WasmFunctionBuilder->Void
		return builder -> emit(builder, failure);
}
