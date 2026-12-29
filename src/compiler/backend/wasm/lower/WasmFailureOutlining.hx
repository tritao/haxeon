package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmTypeEquality;

/**
 * Shares the failing end of runtime checks. Each check calls `RuntimeError.raise` with constants (the failure's kind, no
 * message) and never returns, so the checks of a kind can call one function that passes them:
 *
 *     i32.const 1; ref.null none; call $raise; unreachable      becomes      call $failure; unreachable
 *
 * A large program has tens of thousands of null checks. Only a failing check runs the extra call. The function's name starts with
 * `$`, which `std.StackTrace` leaves out.
 */
class WasmFailureOutlining {
	/** The bytes a function of its own takes besides its code: its size, its locals, its end and its entry in the function section. */
	static inline final FUNCTION_BYTES = 6;

	/** Outlines each failing call with constant arguments that `module` makes often enough to gain by it. */
	public static function run(module:WasmModule):Void {
		var failures:Map<Int, Array<Failure>> = [], found:Array<Failure> = [];
		eachFailure(module, (_, body, start, call, callee) -> {
			var failure = find(failures, body, start, call, callee);
			if (failure == null) {
				failure = new Failure([for (position in start...call + 1) body[position]]);
				found.push(failure);
				var known = failures.get(callee);
				if (known == null)
					failures.set(callee, [failure]);
				else
					known.push(failure);
			}
			failure.count++;
		});
		var type:WasmFunctionType = {parameters: [], results: []}, serial = 0;
		for (failure in found) {
			var arguments = 0;
			for (index in 0...failure.code.length - 1)
				arguments += constantSize(failure.code[index]);
			if (failure.count * arguments <= arguments + 3 + FUNCTION_BYTES)
				continue;
			failure.shared = module.addFunction(new WasmFunction("$failure:" + serial++, type, [],
				failure.code.concat([Unreachable])));
		}
		if (serial == 0)
			return;
		var importCount = module.imports.length,
			last = -1,
			copied = 0,
			output:Array<WasmInstruction> = [];
		function finish():Void {
			if (last < 0)
				return;
			var fn = module.functions[last];
			for (position in copied...fn.body.length)
				output.push(fn.body[position]);
			module.setFunction(importCount + last, new WasmFunction(fn.name, fn.type, fn.locals, output.copy()));
		}
		eachFailure(module, (index, body, start, call, callee) -> {
			var failure = find(failures, body, start, call, callee);
			if (failure == null || failure.shared < 0 || failure.shared == importCount + index)
				return;
			if (index != last) {
				finish();
				last = index;
				copied = 0;
				output.truncate(0);
			}
			for (position in copied...start)
				output.push(body[position]);
			output.push(failure.replacement());
			copied = call + 1;
		});
		finish();
	}

	/** Each call whose arguments are all constants and after which nothing runs, with the position of its first argument. */
	static function eachFailure(module:WasmModule,
			visit:(index:Int, body:Array<WasmInstruction>, start:Int, call:Int, callee:Int) -> Void):Void {
		for (index in 0...module.functions.length) {
			var body = module.functions[index].body;
			for (position in 1...body.length - 1)
				switch body[position] {
					case Call(callee) if (body[position + 1] == Unreachable):
						var start = position - module.functionType(callee).parameters.length;
						if (start < 0 || start == position)
							continue;
						var constant = true;
						for (argument in start...position)
							constant = constant && constantSize(body[argument]) > 0;
						if (constant)
							visit(index, body, start, position, callee);
					default:
				}
		}
	}

	static function find(failures:Map<Int, Array<Failure>>, body:Array<WasmInstruction>, start:Int, call:Int,
			callee:Int):Null<Failure> {
		var known = failures.get(callee);
		if (known == null)
			return null;
		for (failure in known) {
			var equal = true;
			for (argument in start...call)
				equal = equal && sameConstant(failure.code[argument - start], body[argument]);
			if (equal)
				return failure;
		}
		return null;
	}

	/** The least bytes a constant argument takes, or 0 for any other instruction. */
	static function constantSize(instruction:WasmInstruction):Int
		return switch instruction {
			case I32Const(_) | RefNull(_): 2;
			default: 0;
		};

	static function sameConstant(left:WasmInstruction, right:WasmInstruction):Bool
		return switch [left, right] {
			case [I32Const(a), I32Const(b)]: a == b;
			case [RefNull(a), RefNull(b)]: WasmTypeEquality.heapTypes(a, b);
			default: false;
		};
}

private class Failure {
	/** The constants and the call. */
	public final code:Array<WasmInstruction>;

	public var count = 0;

	/** The index of the function that makes the call, or -1. */
	public var shared = -1;

	var call:Null<WasmInstruction>;

	public function new(code:Array<WasmInstruction>)
		this.code = code;

	/** The call of `shared`, one instruction for every site. */
	public function replacement():WasmInstruction
		return call ?? (call = Call(shared));
}
