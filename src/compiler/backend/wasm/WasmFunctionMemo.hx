package compiler.backend.wasm;

import compiler.core.InternalError;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrFunctionStateEquality;

private typedef Entry = {
	final input:IrFunction;
	final output:IrFunction;
}

/**
 * What one Wasm rewrite made of each function in the last build. An entry holds while the function is the same object and `key`,
 * the whole-program facts the rewrite reads besides it, is unchanged. A kept result is frozen, so that a later pass copies it
 * before editing. While `checking` (`CompileOptions.checkReuse`) nothing is reused: every result is made again and compared.
 */
class WasmFunctionMemo {
	var previous:Map<String, Entry> = [];
	var current:Map<String, Entry> = [];
	var key = "";
	var checking = false;

	public function new() {}

	/** Starts a build: the entries of the last one hold if it was made under `key`. */
	public function begin(key:String, checking:Bool):Void {
		if (this.key == key)
			previous = current;
		else
			previous = [];
		current = [];
		this.key = key;
		this.checking = checking;
	}

	/** The result for `input`, or null when it has to be made. */
	public function find(input:IrFunction):Null<IrFunction> {
		if (checking)
			return null;
		var entry = previous.get(input.name);
		if (entry == null || entry.input != input)
			return null;
		current.set(input.name, entry);
		return entry.output;
	}

	/** Records `output` as the result for `input`, and gives it. */
	public function keep(input:IrFunction, output:IrFunction):IrFunction {
		if (checking) {
			var entry = previous.get(input.name);
			if (entry != null && entry.input == input && !IrFunctionStateEquality.same(entry.output, output))
				throw new InternalError('--check-reuse: cached Wasm target IR of "${input.name}" differs from a fresh rewrite');
		}
		if (output != input)
			output.body.freeze(false);
		current.set(input.name, {input: input, output: output});
		return output;
	}
}
