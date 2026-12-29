package compiler.ir.analysis;

import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.analysis.IrEffectQueries.IrHeldEffect;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.passes.IrLicm;
import compiler.ir.pipeline.IrFunctionPass.IrStageRun;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageMemos.IrContributionKey;
import compiler.ir.reuse.IrStageMemos.IrResultCodec;
import compiler.ir.reuse.IrStageMemos.IrStepKey;
import compiler.ir.reuse.IrWalkMemo.IrMethodDependency;
import compiler.ir.reuse.IrWalkMemo.IrProviderDependency;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * What a call of each function of the program may do before it returns, as bits: what its body does (`IrBodyEffects`), and what
 * every function it calls does, however deep. The answer is the least one that satisfies every body, so functions that call each
 * other share what any of them does. A call whose callee is not one body in the program (a method, a closure, a native no pass
 * knows, a C function) may do anything, `UNKNOWN`.
 *
 * Only what a call does *and then returns* counts. A way through a body that ends in a throw is left out: the passes that ask
 * (`IrLicm`, `IrGvn`) leave a function with a handler alone, so such a call ends the caller too, and a function with a handler,
 * which could swallow the throw, is `UNKNOWN` itself.
 *
 * The bits say nothing of whether a call returns or throws. A pass may leave out a repeated call by them (the first one returned),
 * but may neither run one early nor drop one.
 */
class IrFunctionEffects {
	/** It may give memory `__bytes_held` answered for back (`IrHeldEffect.Ends`), or run code no one knows. Implies every other bit. */
	public static inline final MAY_FREE = 1;

	/** It may allocate, so the collector may run. */
	public static inline final MAY_ALLOCATE = 2;

	/** It may write a field, a global or raw memory. */
	public static inline final MAY_WRITE = 4;

	/** It may change an array's length. */
	public static inline final MAY_RESIZE = 8;

	/** Its result may depend on more than its arguments: it reads memory, or makes an object. */
	public static inline final MAY_OBSERVE = 16;

	public static inline final UNKNOWN = 31;

	/** Nothing but computing its result, from its arguments alone. */
	public static inline final PURE = 0;

	/** What each function's body does, kept while the function is the same. */
	@:processWide("a contribution's declaration, only ever read")
	public static final BODIES = new IrContributionKey<IrBodyEffects>("ir-body-effects", IrBodyEffects.same,
		IrBodyEffects.write, IrBodyEffects.readStored);

	/**
	 * The program's effects by function key (`IrSymbol.functionKey`), without the functions that are `UNKNOWN`. One that is unknown by
	 * its own body therefore changes nothing by joining or leaving, as a callee that is absent is unknown too.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final SOLVED = IrStepKey.withValues("ir-function-effects", IrBodyEffects.same, BODIES,
		new IrResultCodec<Map<Int, Int>>(writeEffects, readEffects), IrBodyEffects.isUnknown,
		IrProviderDependency.IgnoresProviders, IrMethodDependency.IgnoresMethods);

	/** The effects of `functions` in a build without a session. */
	public static function solve(functions:Array<IrFunction>):Map<Int, Int> {
		var bodies = readAll(functions);
		return propagate(functions, index -> bodies[index]);
	}

	/**
	 * The effects of `functions` in a session, which keeps them while every body does the same. The map is the last build's object
	 * whenever it says the same, so whoever holds it tells by identity that no function's effects changed.
	 */
	public static function solveInSession(memos:IrStageMemos, program:IrProgram, functions:Array<IrFunction>,
			run:Null<IrStageRun>):Map<Int, Int> {
		var step = SOLVED.of(memos),
			stored = BODIES.of(memos),
			previous = step.previousResult();
		if (previous == null && !memos.checks) {
			var missing = [for (fn in functions) if (stored.of(fn) == null) fn];
			for (fn in missing)
				memos.unpack(fn);
			var made = readAll(missing);
			for (index in 0...missing.length)
				stored.keep(missing[index], made[index]);
		}
		var kept = step.kept(memos.database, program, functions, [], [], fn -> stored.made(fn, IrBodyEffects.read),
			run);
		if (kept != null) {
			if (memos.checks && !sameEffects(kept, solve(functions)))
				throw new InternalError("--check-reuse: the kept function effects differ from the program's");
			return kept;
		}
		step.begin(memos.database);
		var made = propagate(functions, index -> step.summary(functions[index]));
		if (previous != null && sameEffects(previous, made))
			made = previous;
		step.end(memos.database, made);
		return made;
	}

	static function readAll(functions:Array<IrFunction>):Array<IrBodyEffects> {
		var threads = functions.length >= IrFunctionStages.PARALLEL_MIN_FUNCTIONS ? IrFunctionStages.irThreads() : 1;
		if (threads <= 1)
			return [for (fn in functions) IrBodyEffects.read(fn)];
		var bodies:Array<Null<IrBodyEffects>> = [];
		bodies.resize(functions.length);
		Parallel.forEachWith(functions.length, threads, () -> 0,
			(index, _) -> bodies[index] = IrBodyEffects.read(functions[index]));
		return [for (body in bodies) body ?? IrBodyEffects.UNKNOWN_BODY];
	}

	/** Gives each function its callees' bits until none gains any. A bit is only ever added, so calls in a circle settle as well. */
	static function propagate(functions:Array<IrFunction>, bodyOf:(Int) -> IrBodyEffects):Map<Int, Int> {
		var count = functions.length,
			// By the number of a function's name, its place plus one.
			placeOf:Array<Int> = [],
			bits:Array<Int> = [],
			// The calls of each function, as a list per callee: `firstCall[callee]` and `nextCall` number an entry of `callers` plus one.
			firstCall:Array<Int> = [],
			nextCall:Array<Int> = [],
			callers:Array<Int> = [],
			pending:Array<Int> = [];
		placeOf.resize(IrSymbol.functionKeysGiven());
		for (index in 0...count) {
			var key = functions[index].symbol.functionKey();
			if (key >= placeOf.length)
				placeOf.resize(key + 1 + (key >> 1));
			placeOf[key] = index + 1;
			firstCall.push(0);
		}
		for (index in 0...count) {
			var body = bodyOf(index), own = body.bits;
			for (callee in body.callees) {
				var key = IrSymbol.at(callee).givenFunctionKey(),
					target = key < 0 || key >= placeOf.length ? -1 : placeOf[key] - 1;
				if (target < 0) {
					own = UNKNOWN;
					break;
				}
				callers.push(index);
				nextCall.push(firstCall[target]);
				firstCall[target] = callers.length;
			}
			bits.push(own);
			if (own != PURE)
				pending.push(index);
		}
		while (true) {
			var callee = pending.pop();
			if (callee == null)
				break;
			var given = bits[callee], call = firstCall[callee];
			while (call != 0) {
				var caller = callers[call - 1], both = bits[caller] | given;
				if (both != bits[caller]) {
					bits[caller] = both;
					pending.push(caller);
				}
				call = nextCall[call - 1];
			}
		}
		var known:Map<Int, Int> = [];
		for (index in 0...count)
			if (bits[index] != UNKNOWN)
				known.set(functions[index].symbol.functionKey(), bits[index]);
		return known;
	}

	static function sameEffects(left:Map<Int, Int>, right:Map<Int, Int>):Bool {
		var count = 0;
		for (key => bits in left) {
			if (right.get(key) != bits)
				return false;
			count++;
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	/** Sorted by name, so that the same effects are the same bytes in every process. */
	static function writeEffects(effects:Map<Int, Int>, table:IrFunctionTable, output:QueryStoreWriter):Void {
		var entries = [for (key => bits in effects) {name: IrStageMemos.functionName(key), key: key, bits: bits}];
		entries.sort((left, right) -> Reflect.compare(left.name, right.name));
		output.int(entries.length);
		for (entry in entries) {
			output.writeNamed(IrStageMemos.functionKeys, entry.key, IrStageMemos.functionName);
			output.int(entry.bits);
		}
	}

	static function readEffects(table:IrFunctionTable, input:QueryStoreReader):Map<Int, Int> {
		var effects:Map<Int, Int> = [];
		for (_ in 0...input.count()) {
			var key = input.named(IrStageMemos.functionKeys);
			effects.set(key, input.int());
		}
		return effects;
	}
}

/**
 * What a function's body does by itself, and the functions it calls: read of the body alone, so it holds while the function is the
 * same. It is read without the program's objects, taking what they would have told as the worse of the two.
 */
class IrBodyEffects {
	static final NO_CALLEES:haxe.ds.ReadOnlyArray<Int> = [];
	static inline final MANY_CALLEES = 24;

	@:processWide("immutable")
	public static final UNKNOWN_BODY = new IrBodyEffects(IrFunctionEffects.UNKNOWN, NO_CALLEES);

	/** `IrFunctionEffects`' bits, without those of `callees`. */
	public final bits:Int;

	/** The ids of the symbols it calls that no pass knows by name, each once, in row order; none when `bits` is `UNKNOWN`. */
	public final callees:haxe.ds.ReadOnlyArray<Int>;

	function new(bits:Int, callees:haxe.ds.ReadOnlyArray<Int>) {
		this.bits = bits;
		this.callees = callees;
	}

	public static function read(fn:IrFunction):IrBodyEffects {
		var body = fn.encodedBody();
		if (body.blockCount() == 0 || hasHandler(body))
			return UNKNOWN_BODY;
		var runs = mayThrow(body) ? IrNoGcAudit.blocksThatRun(body) : null,
			bits = IrFunctionEffects.PURE,
			// Few functions call many others: the callees are searched as they are until they are not few.
			seen:Null<Map<Int, Bool>> = null,
			callees:Null<Array<Int>> = null;
		for (block in 0...body.blockCount()) {
			if (runs != null && !runs[block])
				continue;
			var row = body.firstRow(block);
			while (row >= 0) {
				var held = IrEffectQueries.heldEffect(body, row, null);
				if (held == IrHeldEffect.Ends) {
					if (body.opcode(row) != IrOpcode.Call || body.symbol(row).intrinsic() != IrIntrinsic.NotIntrinsic)
						return UNKNOWN_BODY;
					var callee = body.aux(row), known = seen, list = callees;
					if (list == null)
						callees = list = [];
					if (known != null ? !known.exists(callee) : !list.contains(callee)) {
						list.push(callee);
						if (known != null)
							known.set(callee, true);
						else if (list.length == MANY_CALLEES)
							seen = [for (one in list) one => true];
					}
					if (!IrEffectQueries.passesPlainWords(body, row, null))
						bits |= IrFunctionEffects.MAY_ALLOCATE;
				} else
					bits |= rowBits(body, row, held);
				row = body.nextRow(row);
			}
		}
		return new IrBodyEffects(bits, callees ?? NO_CALLEES);
	}

	// Both look at the rows: `mayContain` alone may still say yes of a body that lost its last such row, and what is read of a body
	// must not depend on how it was made.

	static function hasHandler(body:IrBody):Bool {
		if (body.mayContain(IrOpcode.BeginTry))
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.BeginTry)
						return true;
					row = body.nextRow(row);
				}
			}
		return false;
	}

	static function mayThrow(body:IrBody):Bool {
		for (block in 0...body.blockCount()) {
			// A block nothing reaches may have been emptied.
			var end = body.terminatorRow(block);
			if (end < 0)
				continue;
			switch body.opcode(end) {
				case IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Unreachable: return true;
				default:
			}
		}
		return false;
	}

	static function rowBits(body:IrBody, row:Int, held:IrHeldEffect):Int {
		var bits = held == IrHeldEffect.Keeps ? IrFunctionEffects.PURE : IrFunctionEffects.MAY_ALLOCATE;
		if (IrLicm.mayWrite(body, row))
			bits |= IrFunctionEffects.MAY_WRITE;
		if (!IrEffectQueries.keepsArrayLengths(body, row, false, false))
			bits |= IrFunctionEffects.MAY_RESIZE;
		if (!IrEffectQueries.computesFromOperands(body, row))
			bits |= IrFunctionEffects.MAY_OBSERVE;
		return bits;
	}

	public static function same(left:IrBodyEffects, right:IrBodyEffects):Bool {
		if (left.bits != right.bits || left.callees.length != right.callees.length)
			return false;
		for (index in 0...left.callees.length)
			if (left.callees[index] != right.callees[index])
				return false;
		return true;
	}

	public static function isUnknown(effects:IrBodyEffects):Bool
		return effects.bits == IrFunctionEffects.UNKNOWN;

	public static function write(effects:IrBodyEffects, table:IrFunctionTable, output:QueryStoreWriter):Void {
		output.int(effects.bits);
		output.count(effects.callees.length);
		for (callee in effects.callees)
			output.text(IrSymbol.at(callee).name);
	}

	public static function readStored(table:IrFunctionTable, input:QueryStoreReader):IrBodyEffects {
		var bits = input.int(), count = input.count();
		if (count == 0)
			return bits == IrFunctionEffects.UNKNOWN ? UNKNOWN_BODY : new IrBodyEffects(bits, NO_CALLEES);
		return new IrBodyEffects(bits, [for (_ in 0...count) IrSymbol.of(input.text()).id]);
	}
}

/**
 * The effects of the functions a body calls, for a pass that rewrites it. In a session each one asked for is recorded as a fact the
 * rewrite read (`IrFactReader`), so ask only where the answer decides something.
 */
class IrCalleeEffects {
	final effects:Map<Int, Int>;
	final reader:Null<IrFactReader>;
	final factKind:Int;

	/** With `reader`, each callee asked for is read as its fact of `factKind`, keyed by the callee's name. */
	public function new(effects:Map<Int, Int>, ?reader:IrFactReader, factKind = 0) {
		this.effects = effects;
		this.reader = reader;
		this.factKind = factKind;
	}

	/** The bits of `callee` in `effects`: the fact's value. */
	public static function bitsOf(effects:Map<Int, Int>, callee:Null<IrSymbol>):Int
		return callee == null ? IrFunctionEffects.UNKNOWN
			: effects.get(callee.givenFunctionKey()) ?? IrFunctionEffects.UNKNOWN;

	/** The bits of the function the `Call` at `row` calls. */
	public function of(body:IrBody, row:Int):Int {
		var callee = body.symbol(row), facts = reader;
		// A backend makes an intrinsic itself, whatever function has its name.
		if (callee.intrinsic() != IrIntrinsic.NotIntrinsic)
			return IrFunctionEffects.UNKNOWN;
		// A parallel worker only records the read (`IrFunctionPass.readsFactValues`), so the value is looked up here.
		if (facts != null)
			facts.read(factKind, callee.name);
		return bitsOf(effects, callee);
	}

	/** `IrEffectQueries.heldEffect` of the `Call` at `row`. */
	public function heldEffect(body:IrBody, row:Int, objects:Null<IrObjectTable>):IrHeldEffect {
		var bits = of(body, row);
		if (bits & IrFunctionEffects.MAY_FREE != 0)
			return IrHeldEffect.Ends;
		return bits & IrFunctionEffects.MAY_ALLOCATE == 0
			&& IrEffectQueries.passesPlainWords(body, row, objects) ? IrHeldEffect.Keeps : IrHeldEffect.Collects;
	}

	public function mayWrite(body:IrBody, row:Int):Bool
		return of(body, row) & IrFunctionEffects.MAY_WRITE != 0;

	public function mayResize(body:IrBody, row:Int):Bool
		return of(body, row) & IrFunctionEffects.MAY_RESIZE != 0;
}
