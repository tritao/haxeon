package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmClosureIdentity;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolMap;

/** What a call can do to the wasm32 heap. */
private enum abstract CallEffect(Int) {
	/** Nothing is allocated. */
	var Leaf = 0;

	/** Only a failing check allocates, its error, and the call then never returns normally. */
	var Raises = 1;

	/** The call may allocate, or collect, and return. */
	var Allocates = 2;
}

/**
 * Keeps wasm32's root safepoints in step with what lowering emits. A collection runs only inside a call, and what a call
 * can reach is read from the module itself: the runtime's function bodies, never a list of names. Every call a lowered row
 * makes is held against the safepoint the root analysis (`WasmGcRoots`) recorded for it:
 *
 * - a call that may allocate and return must be at a safepoint, else the compilation fails;
 * - a call that allocates only to raise, outside a safepoint and under a handler, roots what is live on that path first.
 *
 * The runtime's own functions root their locals around every call they make (`WasmLinearGc.wrapRuntimeFunctions`).
 */
class WasmLinearSafepointAudit {
	final module:WasmModule;

	/** The functions lowered from the program, by index: each may allocate. */
	final program:Map<Int, Bool>;

	/** Of those, the ones that cannot collect and return (`WasmGcRoots.nonCollecting`), which their own audit holds them to. */
	final quiet:Map<Int, Bool>;

	/** `std.RuntimeError.raise`, or -1 in a module that cannot throw. */
	final raise:Int;

	/** The linked allocator and the collector. */
	final allocating:Array<Int>;

	final effects:Map<Int, CallEffect> = [];

	function new(module:WasmModule, program:Map<Int, Bool>, quiet:Map<Int, Bool>, raise:Int, allocating:Array<Int>) {
		this.module = module;
		this.program = program;
		this.quiet = quiet;
		this.raise = raise;
		this.allocating = allocating;
	}

	public static function of(context:WasmLinearContext, quietSymbols:SymbolMap<Bool>):WasmLinearSafepointAudit {
		var program:Map<Int, Bool> = [],
			quiet:Map<Int, Bool> = [];
		for (fn in context.program.functions) {
			var index = context.functions.get(fn.name);
			// These two have hand-written bodies (WasmLinearClosureAdapters), read like the runtime's.
			if (index != null && fn.name != WasmLinearClosureAdapters.SIGNATURE_FUNCTION
				&& fn.name != WasmClosureIdentity.FUNCTION)
				program.set(index, true);
			if (index != null && quietSymbols.exists(fn.symbol.symbolId()))
				quiet.set(index, true);
		}
		var raise = context.functions.get(StdlibNames.RUNTIME_ERROR_RAISE);
		return new WasmLinearSafepointAudit(context.module, program, quiet, raise == null ? -1 : raise,
			[context.heapAllocFunction, context.collectorFunction]);
	}

	/**
	 * Checks the calls of one row, the instructions of `body` from `start`. `safepoint` is whether the root analysis
	 * recorded one for the row; `failureRoots`, given for a row under a handler that is none, writes the row's root frame
	 * and goes before each call that can only raise.
	 */
	public function row(body:Array<WasmInstruction>, start:Int, safepoint:Bool,
			failureRoots:Null<Array<WasmInstruction>>, where:String):Void {
		if (safepoint)
			return;
		var position = start;
		while (position < body.length) {
			var effect = switch body[position] {
				case Call(callee): effectOf(callee);
				case CallIndirect(_): Allocates;
				default: Leaf;
			};
			if (effect == Allocates)
				fail(body[position], where);
			if (effect == Raises && failureRoots != null) {
				var at = beforeArguments(body, start, position);
				for (index in 0...failureRoots.length)
					body.insert(at + index, failureRoots[index]);
				position += failureRoots.length;
			}
			position++;
		}
	}

	/** Fails if `wrapped`, which surrounds `body` with code of no row, has a call that can allocate beyond those of `body`. */
	public function requireNone(wrapped:Array<WasmInstruction>, body:Array<WasmInstruction>, where:String):Void {
		var calls = 0;
		for (instruction in wrapped)
			if (mayAllocate(instruction))
				calls++;
		for (instruction in body)
			if (mayAllocate(instruction))
				calls--;
		if (calls != 0)
			throw new InternalError('wasm32 allocates outside any safepoint in $where');
	}

	function mayAllocate(instruction:WasmInstruction):Bool
		return switch instruction {
			case Call(callee): effectOf(callee) != Leaf;
			case CallIndirect(_): true;
			default: false;
		};

	function fail(call:WasmInstruction, where:String):Void {
		var name = switch call {
			case Call(callee) if (callee >= module.imports.length):
				module.functions[callee - module.imports.length].name;
			case Call(callee): module.imports[callee].name;
			default: "an indirect call";
		};
		throw new InternalError('wasm32 calls $name, which can allocate, outside a GC safepoint: $where.'
			+ " WasmGcRoots.isSafepoint must count the row.");
	}

	/** Where to insert before the call at `call`: ahead of the plain pushes of its arguments, which outlining matches. */
	function beforeArguments(body:Array<WasmInstruction>, start:Int, call:Int):Int {
		var position = call;
		while (position > start && switch body[position - 1] {
			case LocalGet(_) | I32Const(_): true;
			default: false;
		})
			position--;
		return position;
	}

	/** The worst a call of function `index` can do, over everything it reaches. */
	function effectOf(index:Int):CallEffect {
		var known = effects.get(index);
		if (known != null)
			return known;
		var result = Leaf, pending = [index], seen:Map<Int, Bool> = [index => true];
		while (pending.length > 0 && result != Allocates) {
			var current = pending[pending.length - 1];
			pending.truncate(pending.length - 1);
			if (current == raise || quiet.exists(current))
				result = Raises;
			else if (current < module.imports.length || program.exists(current) || allocating.indexOf(current) >= 0)
				// An import may call back into an export.
				result = Allocates;
			else
				for (instruction in module.functions[current - module.imports.length].body)
					switch instruction {
						case Call(callee) if (!seen.exists(callee)):
							seen.set(callee, true);
							pending.push(callee);
						case CallIndirect(_):
							result = Allocates;
						default:
					}
		}
		effects.set(index, result);
		return result;
	}
}
