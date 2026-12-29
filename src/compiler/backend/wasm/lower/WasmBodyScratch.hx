package compiler.backend.wasm.lower;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.lower.WasmLocalCoalescing.WasmControlFlow;
import std.memory.Arena;

/**
 * What the passes over one function body at a time (`WasmOptimizer`, `WasmLocalCoalescing`) reuse from one function to the next,
 * so that a round of a pass allocates only the instructions it makes. A pass reads `body` and writes what it makes of it to
 * `next`, then `swap` makes that the body; `result` copies the last one out. A worker owns one for as long as it compacts a
 * module's functions and drops it then, so nothing here outlives the phase. Not for sharing between threads.
 */
class WasmBodyScratch {
	/** The tables a compaction arena keeps for the next function; one that needed more gives the rest back. */
	static inline final KEPT_ARENA_BYTES = 262144;

	/** Tables by position, local or block of the current function; a pass gives back its own with `save` and `restore`. */
	public final arena = new Arena();

	/** The instructions of the current function. */
	public var body(default, null):Array<WasmInstruction> = [];

	/** Where a pass writes them anew; `clearNext` empties it. */
	public var next(default, null):Array<WasmInstruction> = [];

	/** The open control frames of a walk, as whatever Int the walk encodes one in. */
	public final frames:Array<Int> = [];

	/** The slots `WasmLocalCoalescing` sorts. */
	public final order:Array<Int> = [];

	/** The basic blocks `WasmLocalCoalescing` works on. */
	public final flow = new WasmControlFlow();

	// Instructions are never changed, so each access of a local is made once and shared by every function that has it.
	final localGets:Array<WasmInstruction> = [];
	final localSets:Array<WasmInstruction> = [];
	final localTees:Array<WasmInstruction> = [];
	final structNews:Array<Null<WasmInstruction>> = [];

	/** The null every struct and array type has, in the fewest bytes. */
	public final nullNone:WasmInstruction = RefNull(None);

	public final zeroI32:WasmInstruction = I32Const(0);
	public final zeroI64:WasmInstruction = I64Const(haxe.Int64.ofInt(0));
	public final zeroF32:WasmInstruction = F32Const(0.0);
	public final zeroF64:WasmInstruction = F64Const(0.0);

	public function new() {}

	/** Starts on a function whose instructions are `source`, which is only read. */
	public function load(source:Array<WasmInstruction>):Void {
		if (arena.capacityBytes() > KEPT_ARENA_BYTES)
			arena.trim();
		else
			arena.reset();
		body.truncate(0);
		for (instruction in source)
			body.push(instruction);
	}

	/** The current function's instructions in an array of their own. */
	public function result():Array<WasmInstruction>
		return body.copy();

	/** Empties `next` and returns it. */
	public function clearNext():Array<WasmInstruction> {
		next.truncate(0);
		return next;
	}

	/** Makes `next` the current function's instructions. */
	public function swap():Void {
		var previous = body;
		body = next;
		next = previous;
	}

	/** The `struct.new` of a type. */
	public function structNew(type:Int):WasmInstruction {
		while (structNews.length <= type)
			structNews.push(null);
		return structNews[type] ?? (structNews[type] = StructNew(type));
	}

	public function localGet(index:Int):WasmInstruction {
		while (localGets.length <= index)
			localGets.push(LocalGet(localGets.length));
		return localGets[index];
	}

	public function localSet(index:Int):WasmInstruction {
		while (localSets.length <= index)
			localSets.push(LocalSet(localSets.length));
		return localSets[index];
	}

	public function localTee(index:Int):WasmInstruction {
		while (localTees.length <= index)
			localTees.push(LocalTee(localTees.length));
		return localTees[index];
	}
}
