package compiler.ir.passes.cleanup;

import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability.IrReachabilitySession;
import compiler.ir.analysis.IrReachability.IrReachabilityWalk;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.passes.cleanup.IrStaticConstants.IrStaticConstant;
import compiler.ir.passes.cleanup.IrStaticConstants.IrStaticConstantResult;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStepKey;
import std.collections.ReadonlyArray;
import std.memory.Arena;
import std.memory.Arena.ArenaSlice;

/**
 * What a function's body gives the folds, kept in place of the body: a session keeps these past the build, and a body held from
 * here could not be let go while its function still stood.
 */
class IrNullFoldFacts {
	/** The function these were read from (`IrFunction.version`), whose body was frozen when a session kept them. */
	public final version:Int;

	/** The edges a walk follows, read with the rest; null for facts only the folds ask for. */
	final walk:Null<IrEdges>;

	@:processWide("shared immutable empty symbol list sentinel, never mutated")
	static final NO_SYMBOLS:Array<SymbolId> = [];
	@:processWide("shared immutable empty read list sentinel, never mutated")
	static final NO_READS:Array<Int> = [];

	/** The integers of a read in `reads`: the symbol read, the type of the receiver (`GLOBAL` for a global), the type it gives. */
	public static inline final READ_STRIDE = 3;

	public static inline final GLOBAL = -1;

	public final globals:ReadonlyArray<SymbolId>;

	/** The globals the function stores a zero to, which `globals` leaves out. */
	public final zeroGlobals:ReadonlyArray<SymbolId>;

	public final fields:ReadonlyArray<SymbolId>;

	/** The distinct reads of a global, or of a field through an object of a class, which some answers may fold (`READ_STRIDE`). */
	public final reads:ReadonlyArray<Int>;

	public final opaque:Bool;

	/** The collector owns the mutable lists. Only completed summaries share empty lists. */
	public function new(version:Int, walk:Null<IrEdges>, globals:Array<SymbolId>, fields:Array<SymbolId>,
			reads:Array<Int>, opaque:Bool, zeroGlobals:Array<SymbolId>) {
		this.version = version;
		this.walk = walk;
		this.globals = globals.length == 0 ? NO_SYMBOLS : globals;
		this.fields = fields.length == 0 ? NO_SYMBOLS : fields;
		this.reads = reads.length == 0 ? NO_READS : reads;
		this.opaque = opaque;
		this.zeroGlobals = zeroGlobals.length == 0 ? NO_SYMBOLS : zeroGlobals;
	}

	static function sameSymbols(a:ReadonlyArray<SymbolId>, b:ReadonlyArray<SymbolId>):Bool {
		if (a.length != b.length)
			return false;
		for (i in 0...a.length)
			if (a[i] != b[i])
				return false;
		return true;
	}

	/** Whether both give a walk the same edges. */
	public static function sameWalked(a:IrNullFoldFacts, b:IrNullFoldFacts):Bool
		return a == b || IrEdges.same(a.edges(), b.edges());

	/** Whether both write values to the same globals and fields. */
	public static function sameWrites(a:IrNullFoldFacts, b:IrNullFoldFacts):Bool
		return a == b || (a.opaque == b.opaque && sameSymbols(a.globals, b.globals) && sameSymbols(a.fields, b.fields)
			&& sameSymbols(a.zeroGlobals, b.zeroGlobals));

	/** Whether both read the same static globals (ignoring field reads, which do not affect `IrStaticConstants`). */
	public static function sameGlobalReads(a:IrNullFoldFacts, b:IrNullFoldFacts):Bool {
		if (a == b)
			return true;
		var ra = a.reads, rb = b.reads, ia = 0, ib = 0;
		while (true) {
			while (ia < ra.length && ra[ia + 1] != GLOBAL)
				ia += READ_STRIDE;
			while (ib < rb.length && rb[ib + 1] != GLOBAL)
				ib += READ_STRIDE;
			var doneA = ia >= ra.length, doneB = ib >= rb.length;
			if (doneA || doneB)
				return doneA && doneB;
			if (ra[ia] != rb[ib])
				return false;
			ia += READ_STRIDE;
			ib += READ_STRIDE;
		}
	}

	/** The class a receiver of `type` is an object of, or null when it is no object of a class. */
	public static function classOf(type:IrType):Null<String>
		return switch IrTypeTools.valueType(type) {
			case Obj(owner): owner.name();
			default: null;
		};

	/** The edges a session's walk follows. */
	public function edges():IrEdges {
		var result = walk;
		if (result == null)
			throw new InternalError("These facts of the null folds were read without the edges a walk follows");
		return result;
	}
}

/** What a walk of the program keeps. */
typedef IrFoldReach = {
	/** What the entry, the exports and the generated runtime roots reach. */
	final reachable:SymbolMap<Bool>;

	/** The unreached methods a reached call names, which stay as declarations; null when there are none. */
	final declared:Null<SymbolMap<Bool>>;
}

/**
 * What decides which reads fold: the globals and fields some function writes a value to, the statics that hold one constant all the
 * same (`IrStaticConstants`), and what cannot fold whatever is written.
 */
class IrNullFoldAnswers {
	final knownGlobals:SymbolMap<Bool>;
	final excludedObjects:Map<String, Bool>;

	/** The functions nothing is folded in, by name (`IrNoGcAudit.unjudged`). */
	final excludedFunctions:Map<String, Bool>;

	final writtenGlobals = new SymbolMap<Bool>();
	final writtenFields = new SymbolMap<Bool>();

	final constants:SymbolMap<IrStaticConstant>;
	final constantResult:IrStaticConstantResult;

	/** Whether some function writes fields no row names (`__reflect_copy`), so no field folds. */
	public var opaque(default, null) = false;

	public function new(knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>, facts:Array<IrNullFoldFacts>,
			excludedFunctions:Map<String, Bool>,
			constantResult:IrStaticConstantResult) {
		this.constantResult = constantResult;
		this.constants = constantResult.constants;
		this.excludedFunctions = excludedFunctions;
		this.knownGlobals = knownGlobals;
		this.excludedObjects = excludedObjects;
		for (fact in facts) {
			for (id in fact.globals)
				writtenGlobals.set(id, true);
			for (id in fact.fields)
				writtenFields.set(id, true);
			if (fact.opaque)
				opaque = true;
		}
	}

	/** Whether `constantResult` still holds without re-walking the program when only `changed` functions moved. */
	public function constantsHoldFor(program:IrProgram, functions:Array<IrFunction>, facts:Array<IrNullFoldFacts>,
			previousFacts:Array<IrNullFoldFacts>, changed:Array<Int>, exportedFunctions:Null<Array<String>>):Bool {
		if (!constantResult.sameProgramInputs(program, exportedFunctions))
			return false;
		var boots = constantResult.walkedBoots;
		for (index in changed) {
			if (boots.exists(functions[index].symbol.symbolId()))
				return false;
			var now = facts[index], prev = previousFacts[index];
			if (!IrNullFoldFacts.sameGlobalReads(now, prev))
				return false;
			if (!IrNullFoldFacts.sameWalked(now, prev)
				&& !constantResult.holdsForCalls(functions[index].symbol.symbolId(), prev.edges(), now.edges()))
				return false;
		}
		return true;
	}

	public function same(other:IrNullFoldAnswers):Bool
		return opaque == other.opaque && IrDeclarationEquality.sameSymbolSet(writtenGlobals, other.writtenGlobals)
			&& IrDeclarationEquality.sameSymbolSet(writtenFields, other.writtenFields)
			&& sameConstants(other.constants)
			&& sameDeclarations(other.knownGlobals, other.excludedObjects, other.excludedFunctions);

	public function sameConstants(other:SymbolMap<IrStaticConstant>):Bool
		return IrStaticConstants.sameConstants(constants, other);

	/** The constant a read that folds to `FOLD_CONSTANT` gives. */
	public function constantOf(id:SymbolId):IrStaticConstant {
		var constant = constants.get(id);
		if (constant == null)
			throw new InternalError("A static folds to a constant it has none of");
		return constant;
	}

	/** Whether the program declares the same globals, and the same classes and functions that cannot fold. */
	public function sameDeclarations(knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>,
			excludedFunctions:Map<String, Bool>):Bool
		return IrDeclarationEquality.sameSymbolSet(this.knownGlobals, knownGlobals)
			&& sameNames(this.excludedObjects, excludedObjects)
			&& sameNames(this.excludedFunctions, excludedFunctions);

	static function sameNames(left:Map<String, Bool>, right:Map<String, Bool>):Bool {
		var count = 0;
		for (name in right.keys()) {
			if (!left.exists(name))
				return false;
			count++;
		}
		for (_ in left)
			count--;
		return count == 0;
	}

	function foldableKind(type:IrType):Int {
		return switch IrTypeTools.valueType(type) {
			case Bool: IrWholeProgramNullFold.FOLD_BOOL;
			case I32: IrWholeProgramNullFold.FOLD_INT;
			case F64: IrWholeProgramNullFold.FOLD_FLOAT;
			default: isNullableReferenceType(type)
				? IrWholeProgramNullFold.FOLD_NULL : IrWholeProgramNullFold.FOLD_NONE;
		};
	}

	function isNullableReferenceType(type:IrType):Bool {
		return switch IrTypeTools.valueType(type) {
			case Obj(nameSym): var name = nameSym.name();
				!excludedObjects.exists(name);
			case Virtual(_) | Function(_, _) | Dyn | Array(_) | Structure(_): true;
			case Nullable(inner): isNullableReferenceType(inner);
			default: false;
		};
	}

	/** What the read in `row` folds to (`FOLD_NULL` and the others), or `FOLD_NONE`. */
	public function kindOf(body:IrBody, row:Int):Int {
		var op = body.opcode(row);
		if (op != IrOpcode.GlobalGet && (op != IrOpcode.FieldGet || opaque))
			return IrWholeProgramNullFold.FOLD_NONE;
		var out = body.output(row);
		if (!out.exists())
			return IrWholeProgramNullFold.FOLD_NONE;
		var id = body.symbol(row).symbolId();
		if (op == IrOpcode.GlobalGet)
			return kindOfRead(id, null, body.valueType(out));
		var receiver = body.operand(row, 0),
			owner = receiver.exists() ? IrNullFoldFacts.classOf(body.valueType(receiver)) : null;
		return owner == null ? IrWholeProgramNullFold.FOLD_NONE : kindOfRead(id, owner, body.valueType(out));
	}

	/** What a read of the global `id`, or of the field `id` through a receiver of class `owner`, folds to when it gives a `type`. */
	function kindOfRead(id:SymbolId, owner:Null<String>, type:IrType):Int {
		if (owner == null) {
			if (!knownGlobals.exists(id))
				return IrWholeProgramNullFold.FOLD_NONE;
			if (!writtenGlobals.exists(id))
				return foldableKind(type);
			var constant = constants.get(id);
			return constant != null && constant.kind == foldableKind(type)
				? IrWholeProgramNullFold.FOLD_CONSTANT : IrWholeProgramNullFold.FOLD_NONE;
		}
		return opaque || writtenFields.exists(id) || excludedObjects.exists(owner)
			? IrWholeProgramNullFold.FOLD_NONE : foldableKind(type);
	}

	/** Whether a read of `fn`, which has these facts, folds. */
	public function folds(fn:IrFunction, facts:IrNullFoldFacts):Bool {
		if (excludedFunctions.exists(fn.name))
			return false;
		var reads = facts.reads, at = 0;
		while (at < reads.length) {
			var receiver = reads[at + 1],
				owner = receiver == IrNullFoldFacts.GLOBAL ? null : IrNullFoldFacts.classOf(IrTypeIds.type(receiver));
			if ((owner != null || receiver == IrNullFoldFacts.GLOBAL)
				&& kindOfRead(compiler.core.Symbol.SymbolId.fromInt(reads[at]), owner,
				IrTypeIds.type(reads[at + 2])) != IrWholeProgramNullFold.FOLD_NONE)
				return true;
			at += IrNullFoldFacts.READ_STRIDE;
		}
		return false;
	}
}

/**
 * A round of folds: the functions it was given, what it read of each and the answers it worked out, and the functions it folded, by
 * place. The next build's round folds and reads the functions that changed alone while the answers stay the same.
 */
class IrNullFoldRound {
	public final functions:Array<IrFunction>;
	public final facts:Array<IrNullFoldFacts>;
	public final answers:IrNullFoldAnswers;
	public final places:Array<Int> = [];
	public final made:Array<IrFunction> = [];

	public function new(functions:Array<IrFunction>, facts:Array<IrNullFoldFacts>, answers:IrNullFoldAnswers) {
		this.functions = functions;
		this.facts = facts;
		this.answers = answers;
	}
}

/** What a build keeps for the next one's folds: each function's facts by name, its rounds, and its prune layouts. */
class IrNullFoldBuild {
	public final facts = new SymbolMap<IrNullFoldFacts>();
	public final rounds:Array<IrNullFoldRound> = [];
	public var receivedRun = 0;
	public var sentRun = 0;
	public final pruneIn:Array<Array<IrFunction>> = [];
	public final pruneOut:Array<Array<IrFunction>> = [];
	public final pruneKeptOut:Array<Array<Int>> = [];
	public final pruneReaches:Array<IrFoldReach> = [];
	public final pruneObjectsIn:Array<Array<IrObject>> = [];
	public final pruneObjectsOut:Array<Array<IrObject>> = [];
	public final pruneRuns:Array<Int> = [];

	public function new() {}
}

/**
 * The folds of one build in a session. What it keeps is a new object per build, so removed functions are let go and a rollback has
 * the last build's again.
 */
class IrNullFoldSession {
	public final memos:IrStageMemos;
	public final previous:Null<IrNullFoldBuild>;
	public final current = new IrNullFoldBuild();

	public final checks:Bool;

	/** The facts read ahead of the functions neither build holds them of (`readAhead`). */
	final ahead = new IrNullFoldReads();

	public function new(memos:IrStageMemos) {
		this.memos = memos;
		checks = memos.checks;
		previous = memos.nullFoldCache.get();
		memos.nullFoldCache.set(current);
	}

	/** Reads on the IR threads the facts of those of `functions` that neither build holds. */
	public function readAhead(functions:Array<IrFunction>):Void {
		if (checks)
			return;
		var missed = [for (fn in functions) if (!holds(fn)) fn];
		if (compiler.ir.pipeline.IrColdReads.threads(missed.length) <= 1)
			return;
		for (fn in missed)
			memos.unpack(fn);
		ahead.read(missed);
	}

	function holds(fn:IrFunction):Bool {
		var key = fn.symbol.symbolId(), found = current.facts.get(key);
		if (found != null && found.version == fn.version)
			return true;
		var old = previous == null ? null : previous.facts.get(key);
		return old != null && old.version == fn.version;
	}

	/** The facts of `fn`: the ones kept of that very function, which leave its body unread, else read from its body. */
	public function facts(fn:IrFunction):IrNullFoldFacts {
		var key = fn.symbol.symbolId(), found = current.facts.get(key);
		if (found != null && found.version == fn.version)
			return found;
		var old = previous == null ? null : previous.facts.get(key);
		// Only the facts of a frozen body are kept, so the function they name has the body they were read from.
		var kept = old != null && old.version == fn.version;
		var result = old != null && kept ? old : ahead.of(fn);
		// The first round's input: a later round gives the functions it folded, which that round keeps itself.
		if (found == null && (kept || fn.bodyFrozen()))
			current.facts.set(key, result);
		return result;
	}

	/** Last build's round `round`, when it folded that far. */
	public function last(round:Int):Null<IrNullFoldRound>
		return previous == null || round >= previous.rounds.length ? null : previous.rounds[round];

	public function keep(round:IrNullFoldRound):Void
		current.rounds.push(round);

	/** The walk before round `round`: last build's while no function it reached gives it anything else. */
	public function reach(program:IrProgram, exported:Null<Array<String>>, round:Int,
			?stageRun:compiler.ir.pipeline.IrFunctionPass.IrStageRun):IrFoldReach {
		var memo = IrWholeProgramNullFold.WALKS[round].of(memos), database = memos.database;
		var kept = memo.kept(database, program, program.functions,
			exported == null ? [program.entryPoint] : [program.entryPoint].concat(exported), [], facts, stageRun);
		if (kept != null) {
			if (checks && !sameReach(IrWholeProgramNullFold.reach(program, exported), kept))
				throw new InternalError('--check-reuse: the post-inline walk $round reused a result that differs from walking the program now');
			return kept;
		}
		memo.begin(database);
		var walk = IrWholeProgramNullFold.walk(program, exported, {
			edges: fn -> memo.summary(fn).edges(),
			find: memo.functionOf,
			signature: memo.signature,
			followed: memo.followEdges(facts -> facts.edges())
		});
		var made = IrWholeProgramNullFold.keeps(program, walk);
		memo.end(database, made,
			(grown, growth) -> walk.goOn(grown, growth) ? IrWholeProgramNullFold.keeps(grown, walk) : null);
		return made;
	}

	static function sameReach(a:IrFoldReach, b:IrFoldReach):Bool
		return IrDeclarationEquality.sameSymbolSet(a.reachable, b.reachable)
			&& IrDeclarationEquality.sameSymbolSet(a.declared, b.declared);
}

/**
 * What a compile outside a session reads of each function for the walks and the folds, in one sweep on the IR threads. A round reads
 * again only the functions the round before folded or declared: the others are the same objects.
 */
private class IrNullFoldReads {
	final byName = new SymbolMap<IrNullFoldRead>();

	public function new() {}

	/** Reads those of `functions` that were not read yet. */
	public function read(functions:Array<IrFunction>):Void {
		var unread = [for (fn in functions) if (find(fn) == null) fn],
			count = unread.length,
			threads = count < IrFunctionStages.PARALLEL_MIN_FUNCTIONS ? 1 : IrFunctionStages.irThreads(),
			made:Array<Null<IrNullFoldRead>> = [];
		made.resize(count);
		if (threads <= 1) {
			var scratch = IrEdges.scratch();
			for (index in 0...count)
				made[index] = new IrNullFoldRead(unread[index], scratch);
		} else
			Parallel.forEachWith(count, threads, IrEdges.scratch,
				(index, scratch) -> made[index] = new IrNullFoldRead(unread[index], scratch));
		for (index in 0...count) {
			var read = made[index];
			if (read != null)
				byName.set(unread[index].symbol.symbolId(), read);
		}
	}

	function find(fn:IrFunction):Null<IrNullFoldFacts> {
		var held = byName.get(fn.symbol.symbolId());
		return held == null || held.fn != fn ? null : held.facts;
	}

	/** The facts of `fn`, with its edges. */
	public function of(fn:IrFunction):IrNullFoldFacts
		return find(fn) ?? IrWholeProgramNullFold.collect(fn, true);
}

private class IrNullFoldRead {
	public final fn:IrFunction;
	public final facts:IrNullFoldFacts;

	public function new(fn:IrFunction, scratch:compiler.ir.analysis.IrEdges.IrEdgeReader) {
		this.fn = fn;
		facts = IrWholeProgramNullFold.collect(fn, true, scratch);
	}
}

private class IrFoldStep {
	public final folded:Bool;
	public final dirty:Null<Array<Int>>;

	public function new(folded:Bool, dirty:Null<Array<Int>>) {
		this.folded = folded;
		this.dirty = dirty;
	}
}

/**
 * Whole-program post-inliner null folding for release builds that prune from the entry (`IrPipeline.target`).
 *
 * Scans all reachable functions for static globals (`GlobalSet`) and reference instance fields (`FieldSet`)
 * that are never written with a non-null value. Folds their reads (`GlobalGet` / `FieldGet`) to `ConstNull`, and the
 * reads of a scalar static that one store gives a constant before anything reads it to that constant (`IrStaticConstants`),
 * runs intra-procedural `IrSccp` + `IrDeadPureValues` on the affected functions to collapse newly dead branches,
 * and re-prunes newly unreachable functions to a small fixed point.
 *
 * This lets optional subsystems gated by lazy static hooks (such as `CustomPaintCache.factory` and
 * `UiContext.customPaint`) tree-shake completely when unused.
 */
class IrWholeProgramNullFold {
	static inline final MAX_ROUNDS = 3;
	public static inline final FOLD_NONE = 0;
	public static inline final FOLD_NULL = 1;
	public static inline final FOLD_BOOL = 2;
	public static inline final FOLD_INT = 3;
	public static inline final FOLD_FLOAT = 4;
	public static inline final FOLD_CONSTANT = 5;

	/** How many lists `collect` spreads a body's distinct reads over, by their symbol: a power of two. */
	static inline final READ_BUCKETS = 64;

	/** The walk before each round of folds and the one after the last, as steps of a session. */
	@:processWide("a step's declaration, only ever read")
	public static final WALKS:Array<IrStepKey<IrNullFoldFacts, IrFoldReach>> = [
		for (round in 0...MAX_ROUNDS + 1)
			new IrStepKey<IrNullFoldFacts, IrFoldReach>("post-inline-walk-" + round, IrNullFoldFacts.sameWalked)
	];

	/** Prunes unreachable post-inliner functions in place without running release null-folding rounds (plain dev builds). */
	public static function pruneOnly(program:IrProgram, exportedFunctions:Null<Array<String>>,
			?memos:IrStageMemos, ?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):Void {
		var received = changes == null ? 0 : changes.producer,
			inRun = changes == null ? null : changes.outputRun(program.functions.length);
		if (changes != null)
			changes.clear();
		var session = memos == null ? null : new IrNullFoldSession(memos),
			reads = memos == null ? new IrNullFoldReads() : null;
		var dirty = prune(program, exportedFunctions, 0, session, reads, inRun, received, false);
		publishChanges(session, memos, changes, received, dirty, program.functions);
	}

	/** Prunes and folds `program` in place; whether anything folded. Nothing folds in `excludedFunctions`, by name. With `memos`, a session's, what is the same as last build is taken from it. */
	public static function run(program:IrProgram, exportedFunctions:Null<Array<String>>, scratch:IrPassScratch,
			?memos:IrStageMemos, ?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges,
			?excludedFunctions:Map<String, Bool>):Bool {
		var received = changes == null ? 0 : changes.producer,
			inRun = changes == null ? null : changes.outputRun(program.functions.length);
		if (changes != null)
			changes.clear();
		var session = memos == null ? null : new IrNullFoldSession(memos),
			reads = memos == null ? new IrNullFoldReads() : null;
		var dirty = prune(program, exportedFunctions, 0, session, reads, inRun, received, true);
		var knownGlobals = new SymbolMap<Bool>();
		for (field in program.staticFields)
			knownGlobals.set(SymbolTable.intern(field.name), true);
		var excludedObjects = unfoldableObjects(program),
			excluded:Map<String, Bool> = excludedFunctions ?? [],
			folded = false;
		for (round in 0...MAX_ROUNDS) {
			var step = fold(program, round, exportedFunctions, knownGlobals, excludedObjects, excluded, scratch,
				session, reads,
				dirty);
			if (!step.folded)
				break;
			folded = true;
			program.index = null;
			var roundRun = session == null ? null : {var prev = session.previous,
				prevRun = step.dirty != null && prev != null && round + 1 < prev.pruneRuns.length
				? prev.pruneRuns[round + 1] : 0;
			new compiler.ir.pipeline.IrFunctionPass.IrStageRun(session.memos.nextRun(), prevRun, step.dirty);
			};
			dirty = prune(program, exportedFunctions, round + 1, session, reads, roundRun, 0);
		}
		publishChanges(session, memos, changes, received, dirty, program.functions);
		return folded;
	}

	static function publishChanges(session:Null<IrNullFoldSession>, memos:Null<IrStageMemos>,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>, received:Int,
			dirty:Null<Array<Int>>, functions:Array<IrFunction>):Void {
		if (session == null || memos == null)
			return;
		var runNumber = memos.nextRun(),
			prev = session.previous;
		session.current.receivedRun = received;
		session.current.sentRun = runNumber;
		if (changes == null)
			return;
		if (!session.checks && dirty != null && prev != null && prev.sentRun != 0
			&& prev.pruneOut.length == session.current.pruneOut.length)
			changes.produced(runNumber, prev.sentRun, dirty, functions.length);
		else if (!session.checks && prev != null && prev.sentRun != 0 && prev.pruneOut.length > 0)
			changes.diffOutputs(runNumber, prev.sentRun, prev.pruneOut[prev.pruneOut.length - 1],
				functions, functions.length);
		else
			changes.produced(runNumber, 0, null, functions.length);
	}

	/** The classes whose fields, and whose values, are laid out so that a null or zero is not what an unwritten one holds. */
	static function unfoldableObjects(program:IrProgram):Map<String, Bool> {
		var excluded = new Map<String, Bool>();
		for (object in program.objects)
			if (object.isValue || object.nativeLayout != null || object.boxedValue != null
				|| object.inlineEnum != null || object.optionalComponents != null || object.nullableResult != null)
				excluded.set(object.name, true);
		function exclude(result:IrType):Void
			switch IrTypeTools.valueType(result) {
				case Obj(nameSym): var name = nameSym.name();
					excluded.set(name, true);
				default:
			}
		for (native in program.natives)
			exclude(native.result);
		for (native in program.cNatives)
			exclude(native.result);
		return excluded;
	}

	/** Round `round`: folds the reads of what no function writes a value to, and simplifies the functions it folded in. */
	static function fold(program:IrProgram, round:Int, exportedFunctions:Null<Array<String>>,
			knownGlobals:SymbolMap<Bool>, excludedObjects:Map<String, Bool>,
			excludedFunctions:Map<String, Bool>,
			scratch:IrPassScratch, session:Null<IrNullFoldSession>, reads:Null<IrNullFoldReads>,
			dirtyIn:Null<Array<Int>>):IrFoldStep {
		var functions = program.functions, last = session == null ? null : session.last(round);
		var sameOrder = last != null && last.functions.length == functions.length;
		var facts:Array<IrNullFoldFacts>, changed:Array<Int> = [], sameWrites = sameOrder;
		if (last != null && sameOrder && dirtyIn != null) {
			facts = dirtyIn.length == 0 ? last.facts : last.facts.copy();
			if (session != null)
				session.readAhead([for (index in dirtyIn) if (last.functions[index] != functions[index])
					functions[index]]);
			for (index in dirtyIn) {
				var fn = functions[index];
				if (last.functions[index] == fn)
					continue;
				var read = session == null ? collect(fn, true) : session.facts(fn);
				facts[index] = read;
				changed.push(index);
				sameWrites = sameWrites && IrNullFoldFacts.sameWrites(read, last.facts[index]);
			}
		} else if (last != null) {
			facts = [];
			facts.reserve(functions.length);
			var prevBySymbol:Null<SymbolMap<Int>> = null;
			for (index in 0...functions.length) {
				var fn = functions[index];
				if (index < last.functions.length && last.functions[index] == fn) {
					facts.push(last.facts[index]);
					continue;
				}
				if (sameOrder && last.functions[index].symbol.symbolId() == fn.symbol.symbolId()) {
					var read = session == null ? collect(fn, true) : session.facts(fn);
					facts.push(read);
					changed.push(index);
					sameWrites = sameWrites && IrNullFoldFacts.sameWrites(read, last.facts[index]);
					continue;
				}
				sameOrder = false;
				sameWrites = false;
				if (prevBySymbol == null) {
					prevBySymbol = new SymbolMap<Int>();
					for (prevIndex in 0...last.functions.length)
						prevBySymbol.set(last.functions[prevIndex].symbol.symbolId(), prevIndex);
				}
				var prevIndex = prevBySymbol.get(fn.symbol.symbolId());
				if (prevIndex != null && last.functions[prevIndex] == fn) {
					facts.push(last.facts[prevIndex]);
					continue;
				}
				var read = session == null ? collect(fn, true) : session.facts(fn);
				facts.push(read);
				changed.push(index);
			}
		} else if (session != null) {
			session.readAhead(functions);
			facts = [];
			facts.reserve(functions.length);
			for (fn in functions)
				facts.push(session.facts(fn));
		} else if (reads != null) {
			reads.read(functions);
			facts = [for (fn in functions) reads.of(fn)];
		} else
			throw new InternalError("the null folds have neither a session nor what they read of the functions");
		var answers:IrNullFoldAnswers;
		if (last != null && sameWrites && sameOrder
			&& last.answers.sameDeclarations(knownGlobals, excludedObjects, excludedFunctions)
			&& last.answers.constantsHoldFor(program, functions, facts, last.facts, changed, exportedFunctions)) {
			answers = last.answers;
		} else {
			answers = new IrNullFoldAnswers(knownGlobals, excludedObjects, facts, excludedFunctions,
				IrStaticConstants.of(program, functions, facts, exportedFunctions));
			if (last != null && !last.answers.same(answers))
				last = null;
		}
		var made = new IrNullFoldRound(session == null ? functions : functions.copy(), facts, answers);
		var outDirty:Null<Array<Int>> = null;
		if (last != null) {
			if (sameOrder) {
				// The functions that did not change fold as they did; the others are read again.
				outDirty = changed.copy();
				var next = 0;
				for (index in changed) {
					next = takeFolded(made, last, next, index);
					if (answers.folds(functions[index], facts[index]))
						foldPlace(made, index, scratch, session);
				}
				takeFolded(made, last, next, functions.length);
			} else {
				// Membership or order shifted while the answers stayed the same: reuse every unchanged function's
				// folded output by symbol identity, and fold only newly added or changed functions.
				var lastFolded:Null<SymbolMap<Int>> = null;
				if (last.places.length > 0) {
					lastFolded = new SymbolMap<Int>();
					for (at in 0...last.places.length)
						lastFolded.set(last.functions[last.places[at]].symbol.symbolId(), at);
				}
				var changedPos = 0;
				for (index in 0...functions.length) {
					if (changedPos < changed.length && changed[changedPos] == index) {
						changedPos++;
						if (answers.folds(functions[index], facts[index]))
							foldPlace(made, index, scratch, session);
						continue;
					}
					if (lastFolded != null) {
						var fn = functions[index], at = lastFolded.get(fn.symbol.symbolId());
						if (at != null) {
							if (last.functions[last.places[at]] == fn) {
								made.places.push(index);
								made.made.push(last.made[at]);
							} else if (answers.folds(functions[index], facts[index]))
								foldPlace(made, index, scratch, session);
						}
					}
				}
			}
			if (session != null && session.checks)
				check(program, made, exportedFunctions, knownGlobals, excludedObjects, excludedFunctions, scratch);
		} else
			for (index in 0...functions.length)
				if (answers.folds(functions[index], facts[index]))
					foldPlace(made, index, scratch, session);
		for (at in 0...made.places.length)
			functions[made.places[at]] = made.made[at];
		if (session != null)
			session.keep(made);
		return new IrFoldStep(made.places.length > 0, outDirty);
	}

	/** Takes what `last` folded from its entry `next` on at the places before `end` that hold the function it was given; the entry after them. */
	static function takeFolded(round:IrNullFoldRound, last:IrNullFoldRound, next:Int, end:Int):Int {
		while (next < last.places.length && last.places[next] < end) {
			var place = last.places[next];
			if (round.functions[place] == last.functions[place]) {
				round.places.push(place);
				round.made.push(last.made[next]);
			}
			next++;
		}
		return next;
	}

	/** Folds the function at `place`; with `session`, it is frozen and registered for packing, as the stages after edit copies. */
	static function foldPlace(round:IrNullFoldRound, place:Int, scratch:IrPassScratch,
			session:Null<IrNullFoldSession>):Void {
		var fn = round.functions[place], edited = fn.encodedBody().forEditing(scratch.bodyBuilder);
		foldReads(edited, round.answers);
		var sccp = IrSccp.worker();
		if (IrSccp.mayHaveBodyCandidates(edited) && sccp.analyze(edited) > 0)
			sccp.apply(edited, scratch);
		IrReceiverCheckElision.runBody(edited, scratch);
		IrDeadPureValues.runBody(edited, scratch);
		var madeFn = IrFunction.ofOwnedBody(edited.freeze(session != null, scratch.bodyBuilder), fn);
		if (session != null) {
			madeFn = session.memos.sharedStage("ir-settled", true).settle(session.memos.database,
				"post-inline-prune", madeFn, scratch.bodyBuilder);
			session.memos.keptFunction(fn, madeFn);
		}
		round.places.push(place);
		round.made.push(madeFn);
	}

	/** `--check-reuse`: the round folds what one that takes nothing from last build folds, to the same functions. */
	static function check(program:IrProgram, round:IrNullFoldRound, exportedFunctions:Null<Array<String>>,
			knownGlobals:SymbolMap<Bool>,
			excludedObjects:Map<String, Bool>,
			excludedFunctions:Map<String, Bool>,
			scratch:IrPassScratch):Void {
		var facts = [for (fn in round.functions) collect(fn, true)],
			fresh = new IrNullFoldRound(round.functions, facts,
				new IrNullFoldAnswers(knownGlobals, excludedObjects, facts, excludedFunctions,
				IrStaticConstants.of(program, round.functions, facts, exportedFunctions)));
		for (place in 0...facts.length)
			if (fresh.answers.folds(round.functions[place], facts[place]))
				foldPlace(fresh, place, scratch, null);
		var same = fresh.places.length == round.places.length;
		for (at in 0...fresh.places.length)
			same = same && fresh.places[at] == round.places[at]
				&& IrFunctionStateEquality.same(fresh.made[at], round.made[at]);
		if (!same)
			throw new InternalError("--check-reuse: the post-inline null folds reused from last build differ from folding the program now");
	}

	/** What a walk of `program` outside a session keeps. */
	public static function reach(program:IrProgram, exportedFunctions:Null<Array<String>>):IrFoldReach
		return reachReading(program, exportedFunctions, new IrNullFoldReads());

	/** `reach`, where `held` holds what the functions gave a walk before and takes what the others give. */
	static function reachReading(program:IrProgram, exportedFunctions:Null<Array<String>>,
			held:IrNullFoldReads):IrFoldReach {
		held.read(program.functions);
		var named = new compiler.ir.pipeline.IrFunctionIndex("reachability", program.functions, null, []);
		named.materialize();
		return keeps(program, walk(program, exportedFunctions, {
			edges: fn -> held.of(fn).edges(),
			find: named.findSymbol,
			signature: _ -> {},
			followed: new compiler.ir.analysis.IrEdges.IrEdgeGivers()
		}));
	}

	/** The walk of `program`; `session` gives a session's the functions and their edges. */
	public static function walk(program:IrProgram, exportedFunctions:Null<Array<String>>,
			?session:IrReachabilitySession):IrReachabilityWalk
		return IrReachability.walkWithGeneratedRuntimeRoots(program, program.entryPoint, exportedFunctions, false,
			session);

	/** What `walk`, of `program`, keeps. */
	public static function keeps(program:IrProgram, walk:IrReachabilityWalk):IrFoldReach {
		var reachable = walk.reachable;
		var declared:Null<SymbolMap<Bool>> = null;
		for (object in program.objects)
			for (method in object.methods) {
				var id = method.functionName.symbolId();
				if (!reachable.exists(id) && walk.callsMethod(method.name)) {
					if (declared == null)
						declared = new SymbolMap<Bool>();
					declared.set(id, true);
				}
			}
		return {reachable: reachable, declared: declared};
	}

	/**
	 * Removes the functions nothing reaches. A method of a class nothing constructs stays as a declaration when a reached
	 * `MethodCall` names it, as the verifier asks (`IrEntryPrune`). Returns the pruned output positions that changed relative
	 * to the previous build's same round when the layout stayed identical; null otherwise.
	 */
	static function prune(program:IrProgram, exportedFunctions:Null<Array<String>>, round:Int,
			session:Null<IrNullFoldSession>, reads:Null<IrNullFoldReads>,
			stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>,
			received:Int, mayMutateOutput:Bool = true):Null<Array<Int>> {
		var reach = session == null ? reachReading(program, exportedFunctions,
			reads ?? new IrNullFoldReads()) : session.reach(program, exportedFunctions, round, stageRun),
			declared = reach.declared,
			fns = program.functions,
			before = fns.length;
		var prev = session == null || session.checks ? null : session.previous;
		if (session != null && prev != null && round < prev.pruneIn.length
			&& prev.pruneReaches[round] == reach
			&& prev.pruneIn[round].length == before
			&& compiler.ir.reuse.IrWalkTables.sameObjectList(prev.pruneObjectsIn[round], program.objects)) {
			var prevIn = prev.pruneIn[round],
				keptOut = prev.pruneKeptOut[round],
				ok = true,
				dirty:Array<Int> = [];
			var fastChanged = (stageRun != null && stageRun.since != 0
				&& (round == 0 ? stageRun.since == prev.receivedRun
				: round < prev.pruneRuns.length && stageRun.since == prev.pruneRuns[round]))
				? stageRun.changed : null;
			var scanCount = fastChanged != null ? fastChanged.length : before;
			for (pos in 0...scanCount) {
				var i = fastChanged != null ? fastChanged[pos] : pos;
				var fn = fns[i], last = prevIn[i];
				if (fn != last) {
					if (fn.symbol.functionKey() != last.symbol.functionKey()
						|| (declared != null && declared.exists(fn.symbol.symbolId()))) {
						ok = false;
						break;
					}
					dirty.push(i);
				}
			}
			if (ok) {
				var nextIn = dirty.length == 0 ? prevIn : prevIn.copy(),
					nextOut = dirty.length == 0 ? prev.pruneOut[round] : prev.pruneOut[round].copy(),
					outDirty:Array<Int> = [];
				for (i in dirty) {
					var fn = fns[i];
					nextIn[i] = fn;
					var outPos = keptOut[i];
					if (outPos >= 0) {
						nextOut[outPos] = fn;
						outDirty.push(outPos);
					}
				}
				var cur = session.current;
				cur.pruneIn.push(nextIn);
				cur.pruneOut.push(nextOut);
				cur.pruneKeptOut.push(keptOut);
				cur.pruneReaches.push(reach);
				cur.pruneObjectsIn.push(prev.pruneObjectsIn[round]);
				cur.pruneObjectsOut.push(prev.pruneObjectsOut[round]);
				cur.pruneRuns.push(stageRun != null ? stageRun.number : 0);
				program.functions = mayMutateOutput ? nextOut.copy() : nextOut;
				program.objects = prev.pruneObjectsOut[round];
				if (outDirty.length > 1)
					outDirty.sort((a, b) -> a - b);
				return outDirty;
			}
		}
		var inCopy = session != null && !session.checks ? fns.copy() : null,
			objsInCopy = session != null && !session.checks ? program.objects.copy() : null,
			keptOut:Null<Array<Int>> = inCopy == null ? null : [];
		if (declared != null) {
			var active = session,
				stubs = active == null ? null : active.memos.sharedStage("ir-settled", true);
			for (i in 0...before) {
				var fn = fns[i];
				if (declared.exists(fn.symbol.symbolId())) {
					var stub = declarationStub(fn);
					fns[i] = active == null || stubs == null ? stub
						: stubs.settle(active.memos.database, "post-inline-prune", stub, null);
				}
			}
		}
		if (keptOut != null) {
			var nextPos = 0;
			for (i in 0...before) {
				var id = fns[i].symbol.symbolId();
				if (reach.reachable.exists(id) || (declared != null && declared.exists(id)))
					keptOut.push(nextPos++);
				else
					keptOut.push(-1);
			}
		}
		IrReachability.prune(program, reach.reachable, declared);
		if (program.functions.length != before || declared != null)
			program.index = null;
		if (session != null && !session.checks && inCopy != null && objsInCopy != null && keptOut != null) {
			var cur = session.current;
			cur.pruneIn.push(inCopy);
			cur.pruneOut.push(program.functions.copy());
			cur.pruneKeptOut.push(keptOut);
			cur.pruneReaches.push(reach);
			cur.pruneObjectsIn.push(objsInCopy);
			cur.pruneObjectsOut.push(program.objects);
			cur.pruneRuns.push(stageRun != null ? stageRun.number : 0);
		}
		return null;
	}

	static function declarationStub(fn:IrFunction):IrFunction {
		var builder = new compiler.ir.IrBuilder();
		for (argument in fn.arguments)
			builder.argument(argument.name, argument.type);
		builder.unreachable();
		return builder.finish(fn.name, fn.result, fn.kind);
	}

	/** What the body of `fn` gives the folds, `walked` with the edges a walk follows, read through `scratch` where many are read. */
	public static function collect(fn:IrFunction, walked:Bool,
			?scratch:compiler.ir.analysis.IrEdges.IrEdgeReader):IrNullFoldFacts {
		var body = fn.encodedBody(), globals:Array<SymbolId> = [], fields:Array<SymbolId> = [];
		var zeroGlobals:Array<SymbolId> = [],
			opaque = false,
			arena = IrScratchArena.worker(),
			mark = arena.save();
		// The distinct reads, copied out at their number. By a hash of the symbol, the last of them with it, and by each the one
		// before (-1 for none): a body reads the same few globals and fields over and over.
		var reading = body.mayContain(IrOpcode.GlobalGet) || body.mayContain(IrOpcode.FieldGet),
			room = reading ? body.rowLimit() : 0,
			noted = arena.alloc<Int>(room * IrNullFoldFacts.READ_STRIDE),
			previous = arena.alloc<Int>(room),
			buckets = arena.alloc<Int>(reading ? READ_BUCKETS : 0),
			count = 0;
		buckets.fill(-1);
		var writing = body.mayContain(IrOpcode.GlobalSet) || body.mayContain(IrOpcode.FieldSet),
			constZeros = arena.allocBytes(writing ? body.valueLimit() : 0);
		if (writing)
			collectConstZeroValues(body, constZeros, arena);
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.GlobalGet | IrOpcode.FieldGet:
						var out = body.output(row), receiver = IrNullFoldFacts.GLOBAL, folds = out.exists();
						if (folds && body.opcode(row) == IrOpcode.FieldGet) {
							var object = body.operand(row, 0);
							// A read through no object of a class never folds.
							folds = object.exists() && IrNullFoldFacts.classOf(body.valueType(object)) != null;
							if (folds)
								receiver = body.valueTypeId(object);
						}
						if (folds) {
							var symbol = body.symbol(row).symbolId().toInt(),
								type = body.valueTypeId(out),
								bucket = symbol & (READ_BUCKETS - 1),
								read = buckets.get(bucket);
							while (read >= 0) {
								var at = read * IrNullFoldFacts.READ_STRIDE;
								if (noted.get(at) == symbol && noted.get(at + 1) == receiver
									&& noted.get(at + 2) == type)
									break;
								read = previous.get(read);
							}
							if (read < 0) {
								var at = count * IrNullFoldFacts.READ_STRIDE;
								noted.set(at, symbol);
								noted.set(at + 1, receiver);
								noted.set(at + 2, type);
								previous.set(count, buckets.get(bucket));
								buckets.set(bucket, count++);
							}
						}
					case IrOpcode.GlobalSet:
						var val:Int = body.operand(row, 0);
						if (val < 0 || val >= constZeros.length || constZeros.get(val) == 0)
							globals.push(body.symbol(row).symbolId());
						else
							zeroGlobals.push(body.symbol(row).symbolId());
					case IrOpcode.FieldSet:
						var val:Int = body.operand(row, 1);
						if (val < 0 || val >= constZeros.length || constZeros.get(val) == 0)
							fields.push(body.symbol(row).symbolId());
					case IrOpcode.StructureSet:
						fields.push(body.symbol(row).symbolId());
					case IrOpcode.Call:
						if (body.symbol(row).name == "__reflect_copy")
							opaque = true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		var reads:Array<Int> = [];
		if (count > 0) {
			reads.resize(count * IrNullFoldFacts.READ_STRIDE);
			for (index in 0...reads.length)
				reads[index] = noted.get(index);
		}
		IrScratchArena.release(arena, mark);
		var edges = !walked ? null : scratch == null ? IrEdges.ofDispatch(body) : IrEdges.copyOfDispatch(body, scratch);
		return new IrNullFoldFacts(fn.version, edges, globals, fields, reads, opaque, zeroGlobals);
	}

	/** Marks in `result`, a byte per value of `body`, the values that are the zero of their type: null, false, 0 or 0.0. */
	static function collectConstZeroValues(body:IrBody, result:ArenaSlice<UInt8>, arena:Arena):Void {
		var count = result.length;
		result.fill(0);
		var hasNull = body.mayContain(IrOpcode.ConstNull),
			hasBool = body.mayContain(IrOpcode.ConstBool),
			hasInt = body.mayContain(IrOpcode.ConstInt),
			hasFloat = body.mayContain(IrOpcode.ConstFloat);
		if (!hasNull && !hasBool && !hasInt && !hasFloat)
			return;
		var boxesNull = hasNull && body.mayContain(IrOpcode.ToDyn),
			constNulls = arena.allocBytes(boxesNull ? count : 0);
		constNulls.fill(0);
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ConstNull:
						var out:Int = body.output(row);
						if (out >= 0 && out < count) {
							result.set(out, 1);
							if (boxesNull)
								constNulls.set(out, 1);
						}
					case IrOpcode.ConstBool if (body.aux(row) == 0):
						var out:Int = body.output(row);
						if (out >= 0 && out < count)
							result.set(out, 1);
					case IrOpcode.ConstInt if (body.aux(row) == 0):
						var out = body.output(row);
						var outId:Int = out;
						if (outId >= 0 && outId < count && body.valueType(out) == I32)
							result.set(outId, 1);
					case IrOpcode.ConstFloat:
						var out = body.output(row);
						var outId:Int = out;
						if (outId >= 0 && outId < count && body.valueType(out) == F64) {
							var v = body.float(row);
							if (v == 0.0 && 1.0 / v > 0.0)
								result.set(outId, 1);
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (boxesNull) {
			for (b in 0...body.blockCount()) {
				var row = body.firstRow(b);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.ToDyn) {
						var src:Int = body.operand(row, 0);
						var out:Int = body.output(row);
						if (src >= 0 && src < count && constNulls.get(src) != 0 && out >= 0 && out < count)
							result.set(out, 1);
					}
					row = body.nextRow(row);
				}
			}
		}
	}

	static function foldReads(body:IrBody, answers:IrNullFoldAnswers):Void
		for (b in 0...body.blockCount()) {
			var row = body.firstRow(b);
			while (row >= 0) {
				var next = body.nextRow(row), kind = answers.kindOf(body, row);
				if (kind != FOLD_NONE) {
					var out = body.output(row), where = body.position(row);
					if (body.opcode(row) == IrOpcode.FieldGet) {
						var checked = body.newValue("$receiver-check", body.typeId(Void));
						body.beginRow();
						body.pushOperand(body.operand(row, 0));
						var check = body.endRow(IrOpcode.Call, checked, IrReceiverCheck.symbol(), where);
						body.linkBefore(b, next, check);
					}
					var constant = kind == FOLD_CONSTANT ? answers.constantOf(body.symbol(row).symbolId()) : null;
					body.beginRow();
					var replacement = constant != null ? switch constant.kind {
						case FOLD_FLOAT: body.endRow(IrOpcode.ConstFloat, out, body.addFloat(constant.floatValue),
							where);
						case FOLD_BOOL: body.endRow(IrOpcode.ConstBool, out, constant.intValue, where);
						default: body.endRow(IrOpcode.ConstInt, out, constant.intValue, where);
					} : switch kind {
						case FOLD_BOOL: body.endRow(IrOpcode.ConstBool, out, 0, where);
						case FOLD_INT: body.endRow(IrOpcode.ConstInt, out, 0, where);
						case FOLD_FLOAT: body.endRow(IrOpcode.ConstFloat, out, body.addFloat(0.0), where);
						default: body.endRow(IrOpcode.ConstNull, out, 0, where);
					};
					body.removeRow(b, row);
					body.linkBefore(b, next, replacement);
				}
				row = next;
			}
		}
}
