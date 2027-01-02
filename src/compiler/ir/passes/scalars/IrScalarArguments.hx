package compiler.ir.passes.scalars;

import std.text.StringBuilder;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrPosition;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrProgramIndex;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.passes.values.IrValuePhiScalarization;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
import compiler.ir.reuse.IrResultCodec.IrStepCodec;
import compiler.ir.reuse.IrStepKey;
import runtime.EnumOf;

/** A direct call `rewriteCalls` replaces by one to a scalar clone, decided on the body before any row of it changes. */
private typedef ScalarCallPlan = {
	final block:Int;
	final row:Int;
	final check:Bool;
	final name:String;
	final variant:ScalarCloneVariant;
	final arguments:Array<IrValueId>;
}

/** Which clone of a candidate a call goes to, by what its receiver becomes. */
private enum abstract ScalarCloneVariant(Int) {
	/** The receiver's slots, as any other value argument's: the call cannot see what the callee writes to it. */
	var Slots = 0;

	/** The receiver's object, for a place others may read or write. */
	var Place = 1;

	/** The receiver's slots, which come back after the result, for the caller to write to a place only it can reach. */
	var Updates = 2;
}

/** The candidates `IrScalarArguments` chose, by name, a session's step (`IrScalarArguments.CHOICE`). */
typedef ScalarArgumentChoice = {
	final candidates:Array<String>;
	final pinned:Array<String>;
	final freshOnly:Array<String>;
	final terminalOnly:Array<String>;

	/** Those of `terminalOnly` whose `Updates` clone keeps no value in an object. */
	final updatable:Array<String>;

	final methodNames:Array<String>;
	final closureTargets:Array<String>;
}

/**
 * Direct-call specialization for nonescaping value arguments; HashLink also supports scalar result slots. On IR bodies
 * (docs/design/IR_CORE_COLUMNS.md, migration): value joins are split first (`IrValuePhiScalarization`), then each candidate is
 * cloned with its value arguments expanded into slots, and direct calls are redirected to the clones in place.
 */
class IrScalarArguments extends compiler.ir.pipeline.IrFunctionPass {
	/** The functions each function takes as closures (`closureNames`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final CLOSURE_NAMES =
		new compiler.ir.reuse.IrContributionKey<std.collections.ReadonlyArray<String>>("ir-closure-names",
		IrObjectTools.sameNames,
		(names, _, output) -> {
			output.count(names.length);
			for (name in names)
				output.text(name);
		}, (_, input) -> [for (_ in 0...input.count()) input.text()]);

	/**
	 * The choice of candidates, a step kept with the store whose summary of a function is what the choice reads of it
	 * (`IrScalarChoiceRead`). Provider registration alone affects neither candidate eligibility nor closure targets.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE =
		new IrStepKey<IrScalarChoiceRead, ScalarArgumentChoice>("scalar-argument-choice",
		IrScalarChoiceRead.same,
		new IrStepCodec<IrScalarChoiceRead, ScalarArgumentChoice>(IrScalarChoiceRead.write,
		IrScalarChoiceRead.read, writeChoice, readChoice), null, null, IrScalarChoiceRead.inert, IgnoresProviders,
		IgnoresInertMethods);

	static function writeChoice(choice:ScalarArgumentChoice, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		for (names in [
			choice.candidates,
			choice.pinned,
			choice.freshOnly,
			choice.terminalOnly,
			choice.updatable,
			choice.methodNames,
			choice.closureTargets
		])
			writeNames(names, output);
	}

	static function readChoice(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):ScalarArgumentChoice {
		var candidates = readNames(input),
			pinned = readNames(input),
			freshOnly = readNames(input),
			terminalOnly = readNames(input),
			updatable = readNames(input),
			methodNames = readNames(input),
			closureTargets = readNames(input);
		return {
			candidates: candidates,
			pinned: pinned,
			freshOnly: freshOnly,
			terminalOnly: terminalOnly,
			updatable: updatable,
			methodNames: methodNames,
			closureTargets: closureTargets
		};
	}

	static function writeNames(names:std.collections.ReadonlyArray<String>,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(names.length);
		for (name in names)
			output.text(name);
	}

	static function readNames(input:compiler.query.QueryStore.QueryStoreReader):Array<String>
		return [for (_ in 0...input.int()) input.text()];

	public static inline final PREFIX = "$scalar-arguments:";

	/** The most arguments a scalar clone may take: HashLink encodes a call's argument count in one byte. */
	static inline final MaxArguments = 255;

	/** How often a body's joins are split again without those whose values need an object (`withoutJoins`). */
	static inline final MaxJoinRounds = 4;

	// Summary bits: what the choice reads of a function.

	/** A function the scalar ABI permits whose signature names a class, which may then be a candidate. */
	static inline final SIGNATURE = 1;

	/** A function that takes closures, whose targets the choice keeps. */
	static inline final CLOSES = 2;

	/**
	 * The fact of a function, by its name: 0 when it is no candidate, else what a call of it reads of the choice (`candidateText`),
	 * interned (`IrStageFacts.intern`).
	 */
	static inline final CANDIDATE = 0;

	/**
	 * The fact of an object, by its name: what a rewrite reads of the declarations for a value of that type, its layout and those
	 * of the value objects it holds (`IrInlineValueLayout.layoutText`), interned; read for each object a rewrite's types name.
	 */
	static inline final LAYOUT = 1;

	/** The fact of the function a method call on an object of the key's class goes to, `class\u0001method`, interned. */
	static inline final METHOD = 2;

	/** The fact of a method name: 1 when a candidate implements a method of that name (`methodNames`), else 0. */
	static inline final METHOD_NAME = 3;

	/** The fact of the choice as a whole, by the empty key: 1 when there is any candidate, else 0. */
	static inline final ANY = 4;

	/**
	 * The fact of a store of a value into an object's field, by `class\u0001field\u0001value class`: 1 when the field, declared
	 * by the class or a base, holds that value inline (`IrScalarReplacement.parentSlotTypeIsInline`), else 0. A clone writes a
	 * value argument stored there into the field's slots, so it is read for each such store a body makes.
	 */
	static inline final INLINE_FIELD = 5;

	/**
	 * The request (`IrFactReader.request`) a rewrite or a clone makes for each clone its body calls that is made only when asked for
	 * (`Place`, `Updates`), by the clone's name: a session replays a held one's, so `finish` learns which clones are called without
	 * reading every body.
	 */
	static inline final CLONE_CALL = 0;

	static inline final PINNED_PREFIX = PREFIX + "$receiver:";
	static inline final UPDATES_PREFIX = PREFIX + "$updates:";

	/** The most slots a receiver may have for a call to pass it and take it back (`Updates`), each a copy on both ways. */
	static inline final MaxUpdatedSlots = 32;

	/** The stage's name, which keys the clones it derives (`IrFunctionStages.derived`). */
	public static inline final STAGE = "scalar-arguments";

	/** Raw result slots and traced leaf carriers may cross only the verified private callable ABI. */
	public static function isPrivateClosureType(type:IrType):Bool
		return switch type {
			case Function(arguments, result):
				var found = IrValueLaneReference.isCarrier(result);
				for (argument in arguments)
					if (IrHlFrameStorage.isArea(argument) || IrValueLaneReference.isCarrier(argument))
						found = true;
				found;
			default: false;
		};

	final program:IrProgram;
	var tableCache:Null<IrObjectTable> = null;
	var layoutsCache:Null<IrInlineValueLayout> = null;
	var resolutionCache:Null<IrMethodResolution> = null;
	final scratch:IrPassScratch;
	final argumentsOnly:Bool;
	/** The stage's input by name, given in `prepare`. */
	var byName:Null<compiler.ir.pipeline.IrFunctionIndex> = null;
	var candidates = new SymbolMap<IrFunction>();
	var pinnedCandidates = new SymbolMap<IrFunction>();
	var freshOnly:Map<String, Bool> = [];
	var terminalOnly:Map<String, Bool> = [];

	/** The candidates whose `Updates` clone a call may take (`mayUpdate`). */
	var updatable:Map<String, Bool> = [];

	var methodNames:Map<String, Bool> = [];
	var clones:Map<String, IrBody> = [];
	var pinnedClones:Map<String, IrBody> = [];
	var updatingClones:Map<String, IrBody> = [];
	/** Clone publication follows input order. IrWalkMemo checks that order even across inert joins and removals. */
	var candidateOrder:Array<String> = [];
	var pinnedOrder:Array<String> = [];

	/** The names of the clones made only when a call selects them that one does (`CLONE_CALL`), in the order first asked for. */
	final calledClones:Array<String> = [];

	final calledCloneSet:Map<String, Bool> = [];

	/** Whether there is any candidate, set once they are chosen: `transform` asks for each function. */
	var anyCandidate = false;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;
	/** The fact of each object's layout (`LAYOUT`), by name. */
	final layouts:(String) -> Int;
	var closureTargetsChosen:Array<String> = [];
	var choiceKept = false;
	var activePrepareCache:Null<compiler.ir.reuse.IrWarmRecords.IrScalarArgumentsPrepareCache> = null;

	/** The version each candidate's clone is made from: its input's (`IrFunction.version`) as the stage starts. */
	var inputs:Map<String, Int> = [];

	/**
	 * Splits value joins and rewrites `program`'s functions and calls for the scalar ABI, on bodies, which this stage encodes when it
	 * is the pipeline's first over bodies. A function that changes becomes its edited body: owned by the next stage: edited in
	 * place, or a copy when a cache holds the body. With `argumentsOnly` (Wasm), no result slots and no receiver checks.
	 */
	public static function rewrite(program:IrProgram, argumentsOnly:Bool = false, ?scratch:IrPassScratch):Void {
		if (scratch == null)
			scratch = new IrPassScratch();
		// Call rewriting judges value arguments by their uses, which a value join hides.
		IrValuePhiScalarization.rewriteBodies(program, scratch);
		program.functions = compiler.ir.pipeline.IrFunctionStages.apply(STAGE,
			new IrScalarArguments(program, argumentsOnly, scratch), program.functions);
	}

	/**
	 * The scalar ABI per function (`IrFunctionPass`) for the pipeline, after its value joins are split. The candidates are chosen
	 * over the whole program each run (`CHOICE`); the rewrite of a function reads of them only what concerns the functions it
	 * names: whether there is any candidate (`ANY`), then whether the function itself, each function it calls or takes as a
	 * closure, and the target of each method call it makes is one and as what (`CANDIDATE`), and which method names a candidate
	 * implements (`METHOD_NAME`, with the target of such a call, `METHOD`). So a change of the candidates rewrites again only the
	 * functions that name one that changed. One that calls a candidate also reads the layout of each object its types and the
	 * signatures of the candidates it calls name (`LAYOUT`), so an edit of a value object it does not reach keeps its rewrite.
	 * The clones are added in `finish`, derived from their candidates' versions with the same reads.
	 */
	public function new(program:IrProgram, argumentsOnly:Bool, scratch:IrPassScratch,
			?stageMemos:compiler.ir.reuse.IrStageMemos) {
		this.program = program;
		this.stageMemos = stageMemos;
		this.argumentsOnly = argumentsOnly;
		this.scratch = scratch;
		layouts = IrInlineValueLayout.layoutFacts(layoutsTable, stageMemos);
	}

	inline function candidateOf(name:String):Null<IrFunction> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : candidates.get(id);
	}

	inline function hasCandidate(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && candidates.exists(id);
	}

	inline function pinnedOf(name:String):Null<IrFunction> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : pinnedCandidates.get(id);
	}

	inline function hasPinned(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && pinnedCandidates.exists(id);
	}

	function objectTable():IrObjectTable {
		var known = tableCache;
		if (known != null)
			return known;
		var built = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		tableCache = built;
		return built;
	}

	function layoutsTable():IrInlineValueLayout {
		var known = layoutsCache;
		if (known != null)
			return known;
		var built = new IrInlineValueLayout(objectTable());
		layoutsCache = built;
		return built;
	}

	function resolutionTable():IrMethodResolution {
		var known = resolutionCache;
		if (known != null)
			return known;
		var built = IrMethodResolution.ofProgram(program);
		resolutionCache = built;
		return built;
	}

	override public function prepareParallel():Void {
		if (!anyCandidate)
			return;
		objectTable();
		layoutsTable();
		resolutionTable();
	}

	/** The run `prepareRun` was told of, while it prepares: the choice's walk then settles the positions that changed alone. */
	var stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex, run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	/**
	 * The candidates, chosen over the whole program from the functions the summaries name: those that may take the scalar ABI
	 * (`SIGNATURE`) and those that take closures (`CLOSES`). In a session the choice is the session's step `CHOICE`, kept while the
	 * program's tables and declarations and what it reads of each function are the same, and the clones are made only when a
	 * stage asks for one.
	 */
	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {
		byName = names;
		var known = stageMemos;
		if (known == null) {
			choose(functions, summaries, null);
			anyCandidate = !candidates.isEmpty() || !pinnedCandidates.isEmpty();
			return;
		}
		var memo = CHOICE.of(known),
			prev = memo.previousResult(),
			run = stageRun,
			prepCache = known.scalarArgumentsPrepareCache.active(known.checks),
			fastChanged = prepCache != null && prev != null && prepCache.choice == prev && run != null
				&& run.since != 0 && run.since == prepCache.preparedRun ? run.changed : null,
			prevFns = if (prev == null || known.checks) null
				else if (fastChanged != null) snapshotChangedPrev(memo, functions, fastChanged)
				else snapshotPrevCandidates(memo, prev),
			kept = memo.kept(known.database, program, functions, [argumentsOnly ? "arguments only" : ""], [],
				choiceRead, run);
		if (kept != null) {
			choiceKept = true;
			if (!known.checks && prepCache != null && prepCache.choice == kept && run != null && run.since != 0
				&& run.since == prepCache.preparedRun && run.changed != null) {
				known.scalarArgumentsPrepareCache.changeInPlace();
				var changedInputs = false;
				for (idx in run.changed) {
					var fn = functions[idx], symId = fn.symbol.symbolId();
					if (prepCache.candidates.exists(symId)) {
						prepCache.candidates.set(symId, fn);
						prepCache.inputs.set(fn.name, fn.version);
						changedInputs = true;
					}
					if (prepCache.pinnedCandidates.exists(symId)) {
						prepCache.pinnedCandidates.set(symId, fn);
						prepCache.inputs.set(fn.name, fn.version);
						changedInputs = true;
					}
				}
				if (changedInputs)
					prepCache.inputsGeneration++;
				prepCache.preparedRun = run.number;
				candidateOrder = kept.candidates;
				pinnedOrder = kept.pinned;
				closureTargetsChosen = kept.closureTargets;
				candidates = prepCache.candidates;
				pinnedCandidates = prepCache.pinnedCandidates;
				freshOnly = prepCache.freshOnly;
				terminalOnly = prepCache.terminalOnly;
				updatable = prepCache.updatable;
				methodNames = prepCache.methodNames;
				inputs = prepCache.inputs;
				activePrepareCache = prepCache;
			} else {
				applyChoice(kept);
				if (known.checks)
					checkChoice(functions, summaries, kept);
				else
					savePrepareCache(known, kept, run);
			}
		} else {
			var canIncremental = prev != null && !memo.wholeChanged() && !known.checks;
			memo.begin(known.database);
			if (canIncremental && prev != null && prevFns != null
				&& tryIncrementalChoice(functions, summaries, memo, prev, prevFns)) {
				choiceKept = true;
				memo.end(known.database, prev);
				savePrepareCache(known, prev, run);
			} else {
				clearChoiceState();
				choose(functions, summaries, memo);
				var next = chosen();
				memo.end(known.database, next);
				for (fn in candidates)
					inputs.set(fn.name, fn.version);
				for (fn in pinnedCandidates)
					inputs.set(fn.name, fn.version);
				if (!known.checks)
					savePrepareCache(known, next, run);
			}
		}
		anyCandidate = !candidates.isEmpty() || !pinnedCandidates.isEmpty();
	}

	function savePrepareCache(known:compiler.ir.reuse.IrStageMemos, choice:ScalarArgumentChoice,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Void {
		var saved:compiler.ir.reuse.IrWarmRecords.IrScalarArgumentsPrepareCache = {
			preparedRun: run == null ? 0 : run.number,
			inputsGeneration: 0,
			choice: choice,
			candidates: candidates,
			pinnedCandidates: pinnedCandidates,
			freshOnly: freshOnly,
			terminalOnly: terminalOnly,
			updatable: updatable,
			methodNames: methodNames,
			inputs: inputs
		};
		known.scalarArgumentsPrepareCache.set(saved);
		activePrepareCache = saved;
	}

	function clearChoiceState():Void {
		candidates = new SymbolMap();
		pinnedCandidates = new SymbolMap();
		freshOnly = [];
		terminalOnly = [];
		updatable = [];
		methodNames = [];
		clones = [];
		pinnedClones = [];
		updatingClones = [];
		candidateOrder = [];
		pinnedOrder = [];
		closureTargetsChosen = [];
		inputs = [];
		activePrepareCache = null;
	}

	function applyChoice(kept:ScalarArgumentChoice):Void {
		candidateOrder = kept.candidates;
		pinnedOrder = kept.pinned;
		closureTargetsChosen = kept.closureTargets;
		for (name in kept.candidates) {
			var fn = candidateNamed(name);
			candidates.set(fn.symbol.symbolId(), fn);
			inputs.set(name, fn.version);
		}
		for (name in kept.pinned) {
			var fn = candidateNamed(name);
			pinnedCandidates.set(fn.symbol.symbolId(), fn);
			inputs.set(name, fn.version);
		}
		for (name in kept.freshOnly)
			freshOnly.set(name, true);
		for (name in kept.terminalOnly)
			terminalOnly.set(name, true);
		for (name in kept.updatable)
			updatable.set(name, true);
		for (name in kept.methodNames)
			methodNames.set(name, true);
	}

	static function snapshotChangedPrev(memo:compiler.ir.reuse.IrWalkMemo<IrScalarChoiceRead, ScalarArgumentChoice>,
			functions:Array<IrFunction>, changed:std.collections.ReadonlyArray<Int>):Map<String, Null<IrFunction>> {
		var result:Map<String, Null<IrFunction>> = [];
		for (pos in changed) {
			var fn = functions[pos];
			result.set(fn.name, memo.functionOf(fn.symbol));
		}
		return result;
	}

	static function snapshotPrevCandidates(memo:compiler.ir.reuse.IrWalkMemo<IrScalarChoiceRead, ScalarArgumentChoice>,
			prev:ScalarArgumentChoice):Map<String, Null<IrFunction>> {
		var result:Map<String, Null<IrFunction>> = [];
		for (name in prev.candidates)
			result.set(name, memo.functionOf(IrSymbol.of(name)));
		for (name in prev.pinned)
			result.set(name, memo.functionOf(IrSymbol.of(name)));
		return result;
	}

	static function sameArgumentNames(left:IrFunction, right:IrFunction):Bool {
		if (left.arguments.length != right.arguments.length)
			return false;
		for (index in 0...left.arguments.length)
			if (left.arguments[index].name != right.arguments[index].name)
				return false;
		return true;
	}

	/**
	 * Re-checks only functions that changed since the previous verified choice when tables, membership,
	 * roles, and closure targets are unchanged. Returns true iff the previous choice remains the exact
	 * fixed-point of `choose` and all changed candidates kept their parameter names, avoiding
	 * re-specializing thousands of unchanged candidates on warm edits.
	 */
	function tryIncrementalChoice(functions:Array<IrFunction>, summaries:Array<Int>,
			memo:compiler.ir.reuse.IrWalkMemo<IrScalarChoiceRead, ScalarArgumentChoice>,
			prev:ScalarArgumentChoice, prevFns:Map<String, Null<IrFunction>>):Bool {
		var closureTargets:Map<String, Bool> = [];
		for (index in 0...functions.length) {
			var names = memo.summary(functions[index]).closures;
			for (name in names)
				closureTargets.set(name, true);
		}
		var sortedClosures = [for (name in closureTargets.keys()) name];
		std.Comparison.sort(sortedClosures);
		if (!sameNames(sortedClosures, prev.closureTargets))
			return false;
		var prevCand:Map<String, Bool> = [for (name in prev.candidates) name => true];
		var prevPinned:Map<String, Bool> = [for (name in prev.pinned) name => true];
		var prevFresh:Map<String, Bool> = [for (name in prev.freshOnly) name => true];
		var prevTerminal:Map<String, Bool> = [for (name in prev.terminalOnly) name => true];
		var prevUpdatable:Map<String, Bool> = [for (name in prev.updatable) name => true];
		var changedCands:Array<IrFunction> = [];
		var changedPinned:Array<IrFunction> = [];
		for (position in 0...functions.length) {
			var fn = functions[position];
			var key = fn.symbol.functionKey();
			if (!memo.functionChanged(key))
				continue;
			if (memo.signatureChanged(key))
				return false;
			var wasCand = prevCand.exists(fn.name);
			var wasPinned = prevPinned.exists(fn.name);
			if (!wasCand && !wasPinned) {
				// A previously rejected candidate whose body changed might now be accepted.
				if (summaries[position] & SIGNATURE != 0 && mayBeCandidate(fn))
					return false;
				continue;
			}
			// `CANDIDATE` fact text includes parameter names (e.g. "this" vs another name), which
			// `IrWalkTables.sameSignature` does not compare. Bail out to full `choose` if any changed.
			var oldFn = prevFns.get(fn.name);
			if (oldFn == null || !sameArgumentNames(oldFn, fn))
				return false;
			var info = evaluateEligibility(fn);
			if (
				info.eligible != wasCand || info.pinnedEligible != wasPinned
					|| info.fresh != prevFresh.exists(fn.name)
					|| info.terminal
					!= prevTerminal.exists(fn.name) // A clone that kept its receiver in an object may do without one now.
					|| (wasCand && info.terminal && !argumentsOnly && !prevUpdatable.exists(fn.name))
					|| (!info.terminal && info.fresh && handsReceiverOn(fn.encodedBody(), prevTerminal))
			)
				return false;
			if (wasCand)
				changedCands.push(fn);
			if (wasPinned)
				changedPinned.push(fn);
		}
		applyChoice(prev);
		if (changedCands.length == 0 && changedPinned.length == 0)
			return true;
		var candidateBodies:Map<String, IrBody> = [
			for (candidate in candidates) candidate.name => candidate.encodedBody()
		];
		var allCandidates = candidateBodies.copy();
		for (pinned in pinnedCandidates)
			allCandidates.set(pinned.name, pinned.encodedBody());
		for (fn in changedCands) {
			var body = fn.encodedBody();
			var retainedValue = false;
			for (index in 0...body.argumentCount()) {
				var arg = body.argument(index);
				if (isValue(body.valueType(arg))) {
					if (!fieldOnly(body, arg, allCandidates))
						retainedValue = true;
					if (freshOnly.exists(body.name)
						&& body.valueName(arg) == "this"
						&& !receiverSnapshotOnly(body, arg, candidateBodies, terminalOnly.exists(body.name)))
						retainedValue = true;
				}
			}
			var specialized = specialize(body, Slots);
			if (keepsValue(body, specialized, 0))
				retainedValue = true;
			if ((retainedValue && !closureTargets.exists(body.name))
				|| (updatable.exists(body.name) && !makeUpdating(body))) {
				clearChoiceState();
				return false;
			}
			clones.set(body.name, specialized);
		}
		for (fn in changedPinned) {
			var body = fn.encodedBody();
			var retainedValue = false;
			for (index in 1...body.argumentCount()) {
				var arg = body.argument(index);
				if (isValue(body.valueType(arg)) && !fieldOnly(body, arg, allCandidates))
					retainedValue = true;
			}
			var specialized = specialize(body, Place);
			if (keepsValue(body, specialized, 1))
				retainedValue = true;
			if (retainedValue) {
				clearChoiceState();
				return false;
			}
			pinnedClones.set(body.name, specialized);
		}
		return true;
	}

	/** Whether `body` calls one of `writers`, methods that write their receiver, on its own receiver or a value field of it. */
	function handsReceiverOn(body:Null<IrBody>, writers:Map<String, Bool>):Bool {
		if (body == null || body.argumentCount() == 0 || !body.isThisValue(body.argument(0)))
			return false;
		var aliases = aliasesOf(body, body.argument(0));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.operandCount(row) > 0 && aliases.exists(body.operand(row, 0))) {
					var target:Null<String> = switch body.opcode(row) {
						case IrOpcode.Call: body.symbol(row).name;
						case IrOpcode.MethodCall:
							resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
						default: null;
					};
					if (target != null && writers.exists(target))
						return true;
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	function evaluateEligibility(fn:IrFunction):{
		eligible:Bool,
		pinnedEligible:Bool,
		fresh:Bool,
		terminal:Bool
	} {
		var body = fn.encodedBody();
		var resultType = IrTypeIds.type(body.result),
			hasValue = isValue(resultType),
			eligible = true,
			pinnedEligible = !argumentsOnly,
			pinnedHasValue = hasValue,
			argumentCount = 0,
			pinnedArgumentCount = 1,
			fresh = false,
			terminal = false;
		if (argumentsOnly && hasValue)
			eligible = false;
		if (hasValue) {
			if (!hasScalarLayout(resultType))
				eligible = false;
			argumentCount++;
			pinnedArgumentCount++;
		}
		for (index in 0...body.argumentCount()) {
			var arg = body.argument(index), type = body.valueType(arg);
			if (!isValue(type)) {
				argumentCount++;
				if (index != 0)
					pinnedArgumentCount++;
				continue;
			}
			hasValue = true;
			if (index != 0)
				pinnedHasValue = true;
			if (body.isThisValue(arg) && !receiverReadOnly(body)) {
				if (receiverSnapshotOnly(body, arg, null))
					fresh = true;
				else if (receiverSnapshotOnly(body, arg, null, true)) {
					fresh = true;
					terminal = true;
				} else
					eligible = false;
			}
			if (!hasScalarLayout(type)) {
				eligible = false;
				if (index != 0)
					pinnedEligible = false;
			}
			argumentCount += slots(type).length;
			if (index != 0)
				pinnedArgumentCount += slots(type).length;
		}
		if (argumentCount > MaxArguments)
			eligible = false;
		if (pinnedArgumentCount > MaxArguments || (isValue(resultType) && !hasScalarLayout(resultType)))
			pinnedEligible = false;
		return {
			eligible: hasValue && eligible,
			pinnedEligible: pinnedEligible && pinnedHasValue && body.argumentCount() > 0
				&& body.isThisValue(body.argument(0)) && isValue(body.valueType(body.argument(0))),
			fresh: fresh,
			terminal: terminal
		};
	}

	/** The function `name` of the program, a candidate. */
	function candidateNamed(name:String):IrFunction {
		var fn = functionNamed(name);
		if (fn == null)
			throw new InternalError('Missing scalar ABI candidate "$name"');
		return fn;
	}

	/** The function `name` of the stage's input, or null. */
	function functionNamed(name:String):Null<IrFunction> {
		var names = byName;
		if (names == null)
			throw new InternalError("The scalar ABI reads its input's functions only once prepared");
		return names.find(name);
	}

	/** What `choose` chose, as names. */
	function chosen():ScalarArgumentChoice {
		function sorted(keys:Iterator<String>):Array<String> {
			var names = [for (name in keys) name];
			std.Comparison.sort(names);
			return names;
		}
		return {
			candidates: candidateOrder,
			pinned: pinnedOrder,
			freshOnly: sorted(freshOnly.keys()),
			terminalOnly: sorted(terminalOnly.keys()),
			updatable: sorted(updatable.keys()),
			methodNames: sorted(methodNames.keys()),
			closureTargets: closureTargetsChosen
		};
	}

	/** `--check-reuse`: choosing again gives the kept choice. */
	function checkChoice(functions:Array<IrFunction>, summaries:Array<Int>, kept:ScalarArgumentChoice):Void {
		var fresh = new IrScalarArguments(program, argumentsOnly, scratch, null);
		fresh.byName = byName;
		fresh.choose(functions, summaries, null);
		var now = fresh.chosen();
		if (!sameNames(now.candidates, kept.candidates) || !sameNames(now.pinned, kept.pinned)
			|| !sameNames(now.freshOnly, kept.freshOnly) || !sameNames(now.terminalOnly, kept.terminalOnly)
			|| !sameNames(now.updatable, kept.updatable)
			|| !sameNames(now.methodNames, kept.methodNames))
			throw new InternalError('--check-reuse: the scalar ABI reused a choice of candidates that differs from choosing now');
	}

	static function sameNames(left:Array<String>, right:Array<String>):Bool
		return IrObjectTools.sameNames(left, right);

	/** Whether `fn` may be a candidate as the program's tables stand: a function the scalar ABI permits with a value in its signature. */
	function mayBeCandidate(fn:IrFunction):Bool
		return IrScalarAbiEligibility.permits(fn.kind, false) && signatureHasValue(fn);

	/**
	 * What the choice reads of `fn` (`CHOICE`): all of it when it may be a candidate, else the functions it takes as closures (none
	 * for the Wasm ABI, which reads them of no function).
	 */
	function choiceRead(fn:IrFunction):IrScalarChoiceRead {
		var closures:std.collections.ReadonlyArray<String> = if (argumentsOnly) [] else closureNames(fn);
		return new IrScalarChoiceRead(mayBeCandidate(fn) ? fn : null, closures);
	}

	/**
	 * The candidates, chosen over the whole program; only functions with a value in their signature are read. In a session the
	 * choice reads each function through `memo` (`choiceRead`).
	 */
	function choose(functions:Array<IrFunction>, summaries:Array<Int>,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrScalarChoiceRead, ScalarArgumentChoice>>):Void {
		// Typed closure signatures are an ABI decision, including forwarding closures.
		// Keep their scalar entry points available before IrScalarClosures rewrites
		// indirect calls; judging those calls against the boxed ABI here creates a
		// cycle that prevents allocation-free forwarding of value arguments/results.
		var closureTargets:Map<String, Bool> = [];
		for (index in 0...functions.length) {
			var names:std.collections.ReadonlyArray<String> = if (memo != null) memo.summary(functions[index]).closures
				else if (!argumentsOnly && summaries[index] & CLOSES != 0) closureNames(functions[index])
				else [];
			for (name in names)
				closureTargets.set(name, true);
		}
		var sortedClosures = [for (name in closureTargets.keys()) name];
		std.Comparison.sort(sortedClosures);
		closureTargetsChosen = sortedClosures;
		// Methods that call out may snapshot only a fresh receiver: a field place can be changed by an alias
		// while the method runs, and must keep its original receiver ABI.
		for (position in 0...functions.length) {
			var fn = functions[position];
			if (summaries[position] & SIGNATURE == 0 || !mayBeCandidate(fn))
				continue;
			var info = evaluateEligibility(fn);
			if (info.fresh)
				freshOnly.set(fn.name, true);
			if (info.terminal)
				terminalOnly.set(fn.name, true);
			if (info.eligible) {
				candidates.set(fn.symbol.symbolId(), fn);
				candidateOrder.push(fn.name);
			}
			if (info.pinnedEligible) {
				pinnedCandidates.set(fn.symbol.symbolId(), fn);
				pinnedOrder.push(fn.name);
			}
		}
		// A method that hands its receiver to one that writes it writes it too, however many calls lie between.
		var handing = [for (name in freshOnly.keys()) if (!terminalOnly.exists(name)) name], found = true;
		while (found) {
			found = false;
			for (name in handing)
				if (!terminalOnly.exists(name) && handsReceiverOn(functionNamed(name)?.encodedBody(), terminalOnly)) {
					terminalOnly.set(name, true);
					found = true;
				}
		}
		for (object in program.objects)
			for (method in object.methods) {
				var methodId = method.functionName.symbolId();
				if (candidates.exists(methodId) || pinnedCandidates.exists(methodId))
					methodNames.set(method.name, true);
			}
		// Do not redirect a call if reconstructing its value arguments would allocate in the clone. In particular,
		// handler edges can keep an otherwise field-only value alive across blocks.
		// Track which surviving candidates reference each callee so rounds 2+ only re-specialize callers of
		// candidates rejected in the previous round instead of re-running specialize() over the whole program.
		var callersOf:Map<String, Array<IrFunction>> = [];
		var pinnedCallersOf:Map<String, Array<IrFunction>> = [];
		inline function addEdge(map:Map<String, Array<IrFunction>>, target:String, caller:IrFunction):Void {
			var list = map.get(target);
			if (list == null) {
				list = [];
				map.set(target, list);
			}
			list.push(caller);
		}
		function recordEdges(fn:IrFunction, isPinned:Bool):Void {
			var body = fn.encodedBody();
			var seen:Map<String, Bool> = [];
			var targetMap = isPinned ? pinnedCallersOf : callersOf;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var target:Null<String> = switch body.opcode(row) {
						case IrOpcode.Call: body.symbol(row).name;
						case IrOpcode.MethodCall:
							resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
						default: null;
					};
					if (target != null && !seen.exists(target) && target != fn.name) {
						seen.set(target, true);
						addEdge(targetMap, target, fn);
					}
					row = body.nextRow(row);
				}
			}
		}
		clones = [];
		pinnedClones = [];
		if (!argumentsOnly)
			for (name in terminalOnly.keys())
				if (hasCandidate(name))
					updatable.set(name, true);
		var checkCands:Null<Array<IrFunction>> = null;
		var checkPinned:Null<Array<IrFunction>> = null;
		var firstRound = true;
		var changed = true;
		while (changed) {
			changed = false;
			var candidateBodies = [for (candidate in candidates) candidate.name => candidate.encodedBody()],
				allCandidates = candidateBodies.copy();
			for (pinned in pinnedCandidates)
				allCandidates.set(pinned.name, pinned.encodedBody());
			var rejected:Array<String> = [];
			var candList = firstRound ? functions : (checkCands ?? []);
			for (fn in candList) {
				var fnId = fn.symbol.symbolId(),
					candidate = candidates.get(fnId),
					body = candidate == null ? null : candidate.encodedBody();
				if (body != null) {
					if (firstRound)
						recordEdges(fn, false);
					var retainedValue = false;
					for (index in 0...body.argumentCount()) {
						var arg = body.argument(index);
						if (isValue(body.valueType(arg))) {
							if (!fieldOnly(body, arg, allCandidates))
								retainedValue = true;
							if (freshOnly.exists(body.name)
								&& body.valueName(arg) == "this"
								&& !receiverSnapshotOnly(body, arg, candidateBodies, terminalOnly.exists(body.name)))
								retainedValue = true;
						}
					}
					var specialized = specialize(body, Slots);
					if (keepsValue(body, specialized, 0))
						retainedValue = true;
					if (retainedValue && !closureTargets.exists(body.name)) {
						candidates.remove(fnId);
						clones.remove(body.name);
						rejected.push(body.name);
						changed = true;
					} else {
						clones.set(body.name, specialized);
						if (updatable.exists(body.name) && !makeUpdating(body)) {
							updatable.remove(body.name);
							updatingClones.remove(body.name);
							rejected.push(body.name);
							changed = true;
						}
					}
				}
			}
			var pinList = firstRound ? functions : (checkPinned ?? []);
			for (fn in pinList) {
				var fnId = fn.symbol.symbolId(),
					candidate = pinnedCandidates.get(fnId),
					body = candidate == null ? null : candidate.encodedBody();
				if (body != null) {
					if (firstRound)
						recordEdges(fn, true);
					var retainedValue = false;
					for (index in 1...body.argumentCount()) {
						var arg = body.argument(index);
						if (isValue(body.valueType(arg)) && !fieldOnly(body, arg, allCandidates))
							retainedValue = true;
					}
					var specialized = specialize(body, Place);
					if (keepsValue(body, specialized, 1))
						retainedValue = true;
					if (retainedValue) {
						pinnedCandidates.remove(fnId);
						pinnedClones.remove(body.name);
						rejected.push(body.name);
						changed = true;
					} else
						pinnedClones.set(body.name, specialized);
				}
			}
			firstRound = false;
			if (changed) {
				var seenC:Map<String, Bool> = [];
				var seenP:Map<String, Bool> = [];
				checkCands = [];
				checkPinned = [];
				for (name in rejected) {
					// Still a candidate, it lost its `Updates` clone, which it may call itself.
					var own = candidateOf(name);
					if (own != null && !seenC.exists(name)) {
						seenC.set(name, true);
						checkCands.push(own);
					}
					var callers = callersOf.get(name);
					if (callers != null)
						for (caller in callers)
							if (!seenC.exists(caller.name) && hasCandidate(caller.name)) {
								seenC.set(caller.name, true);
								checkCands.push(caller);
							}
					var pCallers = pinnedCallersOf.get(name);
					if (pCallers != null)
						for (caller in pCallers)
							if (!seenP.exists(caller.name) && hasPinned(caller.name)) {
								seenP.set(caller.name, true);
								checkPinned.push(caller);
							}
				}
			}
		}
		// Specialization can reject an initially eligible function.
		candidateOrder = [for (name in candidateOrder) if (hasCandidate(name)) name];
		pinnedOrder = [for (name in pinnedOrder) if (hasPinned(name)) name];
		for (name in [for (name in updatable.keys()) name])
			if (!hasCandidate(name)) {
				updatable.remove(name);
				updatingClones.remove(name);
			}
	}

	/**
	 * Makes the `Updates` clone of `body`, of a candidate that writes its receiver, or returns false when the clone keeps the
	 * receiver or another value in an object. It is made with the choice, as the candidate's body is then as the stage was given
	 * it: the stage rewrites a body no cache holds in place.
	 */
	function makeUpdating(body:IrBody):Bool {
		var specialized = specialize(body, Updates);
		if (keepsValue(body, specialized, 0))
			return false;
		updatingClones.set(body.name, specialized);
		return true;
	}

	override public function summarize(fn:IrFunction):Int {
		var flags = 0;
		if (IrScalarAbiEligibility.permits(fn.kind, false) && namesObject(fn))
			flags |= SIGNATURE;
		if (closureNames(fn).length > 0)
			flags |= CLOSES;
		return flags;
	}

	/** Whether `fn`'s signature names a class: only such a function can have a value in it, whichever classes are values. */
	static function namesObject(fn:IrFunction):Bool {
		inline function isObject(type:IrType):Bool
			return type.match(Obj(_));
		if (isObject(fn.result))
			return true;
		for (argument in fn.arguments)
			if (isObject(argument.type))
				return true;
		return false;
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameT = stage.sameTables(program);
		return sameT && !signaturesChanged && choiceKept;
	}

	override public function fact(kind:Int, key:String):Int {
		switch kind {
			case ANY:
				return anyCandidate ? 1 : 0;
			case CANDIDATE:
				// Without a session a read is answered here and checked by nothing, so no text is made for it.
				var text = stageMemos == null ? null : candidateText(key);
				return text == null ? 0 : intern(text);
			case METHOD_NAME:
				return methodNames.exists(key) ? 1 : 0;
			case LAYOUT:
				return layouts(key);
			case INLINE_FIELD:
				var parts = key.split("\u0001");
				return IrScalarReplacement.parentSlotTypeIsInline(Obj(SymbolTable.intern(parts[0])), parts[1], parts[2],
					objectTable()) ? 1 : 0;
			case _:
				var parts = key.splitOnce("\u0001") ?? {before: "", after: key};
				return intern(resolveMethod(Obj(SymbolTable.intern(parts.before)),
					parts.after) ?? "");
		}
	}

	/** A number for `text` in the session's facts; without a session nothing is checked again, so any number does. */
	function intern(text:String):Int {
		var known = stageMemos;
		return known == null ? 0 : known.stageFacts.intern(text);
	}

	/**
	 * What a call of the function `name` reads of the choice (`CANDIDATE`), or null when it is no candidate: whether it is a
	 * candidate and a receiver-preserving one, whether it may take only a fresh or a terminal receiver, and the signature a
	 * redirected call is made from, its arguments' names and types and its result.
	 */
	function candidateText(name:String):Null<String> {
		// Most functions asked for are no candidate: one look for the name's symbol answers for them.
		var id = SymbolTable.known(name);
		if (id.isNone())
			return null;
		var pinned = pinnedCandidates.get(id), candidate = candidates.get(id);
		var fn:Null<IrFunction> = candidate != null ? candidate : pinned;
		if (fn == null)
			return null;
		var text = new StringBuilder();
		text.append(candidate != null ? "c" : "-");
		text.append(pinned != null ? "p" : "-");
		text.append(freshOnly.exists(name) ? "f" : "-");
		text.append(terminalOnly.exists(name) ? "t" : "-");
		text.append(updatable.exists(name) ? "u" : "-");
		for (argument in fn.arguments) {
			text.append("|");
			text.append(argument.name);
			text.append(":");
			IrTypeIdentity.write(text, argument.type);
		}
		text.append("|");
		IrTypeIdentity.write(text, fn.result);
		return text.toString();
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return stageMemos == null;

	override public function readsFactValues():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		var body = fn.encodedBody();
		// The calls a function makes go to a candidate or not by what it reads of each function it names (`CANDIDATE`); a method
		// call's target by the classes (`METHOD`), and a rewrite's slots by the layouts of the objects it names (`LAYOUT`).
		reader.read(ANY, "");
		if (!anyCandidate)
			return fn;
		reader.read(CANDIDATE, fn.name);
		// A candidate's body lives on in its clone; the original forwards to it.
		if (candidates.exists(fn.symbol.symbolId())) {
			readLayouts(body, reader);
			var forwarding = forwarder(body);
			if (forwarding != null)
				return forwarding;
		}
		var calls = readCandidateCalls(body, reader);
		if (calls)
			readLayouts(body, reader);
		var rewritten = rewriteFunction(fn, body, calls);
		if (rewritten != fn)
			requestCloneCalls(rewritten.encodedBody(), reader);
		return rewritten;
	}

	/** Asks, through `reader`, for each clone `body` calls that is made only when asked for (`CLONE_CALL`). */
	function requestCloneCalls(body:IrBody, reader:compiler.ir.reuse.IrFactReader):Void {
		if (pinnedCandidates.isEmpty() && !terminalOnly.iterator().any(_ -> true))
			return;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call, IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						var name = body.symbol(row).name;
						if (name.startsWith(PINNED_PREFIX) || name.startsWith(UPDATES_PREFIX))
							reader.request(CLONE_CALL, Void, name);
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * Reads, through `reader`, what `body` names of the choice: each function it calls or takes as a closure (`CANDIDATE`), each
	 * method name it calls (`METHOD_NAME`) and, for a method a candidate implements, the call's target (`METHOD`, then that
	 * target's `CANDIDATE`); and the layouts of the objects each candidate's signature names, which a redirected call reads
	 * (`LAYOUT`). Returns whether `body` calls a candidate or such a method at all, directly or through a closure, which only
	 * then may a rewrite change.
	 */
	function readCandidateCalls(body:IrBody, reader:compiler.ir.reuse.IrFactReader):Bool {
		var calls = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.MethodCall:
						var method = body.symbol(row).name;
						reader.read(METHOD_NAME, method);
						if (methodNames.exists(method)) {
							var receiver = body.valueType(body.operand(row, 0));
							switch receiver {
								case Obj(nameSym): var name = nameSym.name();
									reader.read(METHOD, name + "\u0001" + method);
								default:
							}
							var target = resolveMethod(receiver, method);
							if (target != null) {
								reader.read(CANDIDATE, target);
								readSignatureLayouts(target, reader);
							}
							calls = true;
						}
					case IrOpcode.Call, IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						var sym = body.symbol(row), name = sym.name, symId = sym.symbolId();
						reader.read(CANDIDATE, name);
						if (candidates.exists(symId) || pinnedCandidates.exists(symId)) {
							readSignatureLayouts(name, reader);
							calls = true;
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		return calls;
	}

	/**
	 * Reads, through `reader`, the layout of each object the types of `body` name (`LAYOUT`): its values', its result's and its
	 * type operands'; and, for each store of a value into a field, whether the field holds it inline (`INLINE_FIELD`). Without a
	 * session no fact is checked again, so nothing is read.
	 */
	function readLayouts(body:IrBody, reader:compiler.ir.reuse.IrFactReader):Void {
		if (stageMemos == null)
			return;
		var seen:Map<Int, Bool> = [];
		inline function readType(id:Int):Void
			if (id >= 0 && !seen.exists(id)) {
				seen.set(id, true);
				readTypeLayouts(IrTypeIds.type(id), reader);
			}
		readType(body.result);
		for (value in 0...body.valueLimit())
			readType(body.valueTypeId(IrValueId.of(value)));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.TypeValue:
						readType(body.aux(row));
					case IrOpcode.FieldSet:
						switch [body.valueType(body.operand(row, 0)), body.valueType(body.operand(row, 1))] {
							case [Obj(owner), Obj(value)] if (isValue(Obj(value))):
								reader.read(INLINE_FIELD, owner.name() + "\u0001" + body.symbol(row).name + "\u0001"
									+ value.name());
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
	}

	/** Reads, through `reader`, the layouts of the objects the signature of the candidate `name` names (`LAYOUT`). */
	function readSignatureLayouts(name:String, reader:compiler.ir.reuse.IrFactReader):Void {
		var fn:Null<IrFunction> = candidateOf(name);
		if (fn == null)
			fn = pinnedOf(name);
		if (fn == null || stageMemos == null)
			return;
		for (argument in fn.arguments)
			readTypeLayouts(argument.type, reader);
		readTypeLayouts(fn.result, reader);
	}

	/** Reads, through `reader`, the layout of each object `type` names (`LAYOUT`), whether a value object or not. */
	static function readTypeLayouts(type:IrType, reader:compiler.ir.reuse.IrFactReader):Void
		switch type {
			case Obj(nameSym): var name = nameSym.name();
				reader.read(LAYOUT, name);
			case Nullable(inner), Array(inner), Iterator(inner):
				readTypeLayouts(inner, reader);
			case Function(arguments, result):
				for (argument in arguments)
					readTypeLayouts(argument, reader);
				readTypeLayouts(result, reader);
			default:
		}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (kind != CLONE_CALL || name == null)
			throw new InternalError("The scalar ABI asks only for the clones its calls select");
		var source = cloneSource(name),
			made = cloneVariant(name) == Updates ? hasCandidate(source) : hasPinned(source);
		if (made && !calledCloneSet.exists(name)) {
			calledCloneSet.set(name, true);
			calledClones.push(name);
		}
	}

	/** The variant of a clone made only when asked for, by its name. */
	static function cloneVariant(name:String):ScalarCloneVariant
		return name.startsWith(UPDATES_PREFIX) ? Updates : Place;

	/** The candidate of a clone made only when asked for, by its name. */
	static function cloneSource(name:String):String
		return name.removePrefix(cloneVariant(name) == Updates ? UPDATES_PREFIX : PINNED_PREFIX);

	override public function finishAppends():Bool
		return true;

	/**
	 * The candidates' clones and the other ones a call selects (`CLONE_CALL`), which follow the rewritten functions: in a session last
	 * build's list itself while the choice, the objects, the clones the rewrites asked for and each published
	 * clone's candidate version are the same (`IrStageMemos.scalarArgumentsFinishCache`), its derived memos held.
	 */
	override public function finishAppended(rewritten:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		if (candidateOrder.length == 0 && calledClones.length == 0)
			return [];
		var known = stageMemos,
			caches = choiceKept && known != null && !known.checks,
			cache = caches && known != null ? known.scalarArgumentsFinishCache.get() : null;
		if (cache != null && known != null && cachedFinishHolds(cache)) {
			var derivedKind = known.sharedStage("ir-derived", true).functions, database = known.database;
			for (slot in cache.derivedSlots)
				derivedKind.hold(database, slot);
			return cache.appended;
		}
		var asked = caches ? calledClones.copy() : null;
		var appended:Array<IrFunction> = [];
		// Every candidate left has its clone.
		for (name in candidateOrder)
			appended.push(publish(name, Slots));
		if (calledClones.length > 0) {
			// The other variants are only useful when a rewritten call selects one: those the rewrites asked for, and those
			// the clones published here ask for in turn (`CLONE_CALL`). An unused variant still consumes module and JIT metadata.
			var published:Map<String, IrFunction> = [], next = 0;
			while (next < calledClones.length) {
				var name = calledClones[next++];
				published.set(name, publish(cloneSource(name), cloneVariant(name)));
			}
			function append(names:Array<String>, variant:ScalarCloneVariant):Void
				for (name in names) {
					var clone = published.get(cloneName(name, variant));
					if (clone != null)
						appended.push(clone);
				}
			append(pinnedOrder, Place);
			append(candidateOrder, Updates);
		}
		if (asked != null && known != null) {
			var derivedQueries = known.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				derivedSlots:Array<Int> = [];
			for (fn in appended) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey(STAGE, fn.symbol.functionKey()));
				if (slot >= 0)
					derivedSlots.push(slot);
			}
			var sources = candidateOrder.concat([for (name in calledClones) cloneSource(name)]),
				prep = activePrepareCache;
			known.scalarArgumentsFinishCache.set({
				candidates: candidateOrder,
				pinned: pinnedOrder,
				objectsIn: program.objects.copy(),
				asked: asked,
				sources: sources,
				versions: [for (name in sources) inputs.get(name) ?? 0],
				appended: appended,
				derivedSlots: derivedSlots,
				prepareCache: prep,
				inputsGeneration: prep == null ? 0 : prep.inputsGeneration
			});
		}
		return appended;
	}

	/** Whether `cache`, last build's `finishAppended`, is what it appends now. */
	function cachedFinishHolds(cache:compiler.ir.reuse.IrWarmRecords.IrScalarArgumentsFinishCache):Bool {
		if (!sameOrder(cache.candidates, candidateOrder) || !sameOrder(cache.pinned, pinnedOrder)
			|| !sameOrder(cache.asked, calledClones)
			|| !compiler.ir.reuse.IrWalkTables.sameObjectList(cache.objectsIn, program.objects))
			return false;
		var prep = activePrepareCache;
		if (prep != null && cache.prepareCache == prep && cache.inputsGeneration == prep.inputsGeneration)
			return true;
		// The clones read the choice, the objects and their candidates' bodies, and those of the candidates they call, each a
		// published clone's candidate: the same versions make the same clones, asking for the same others.
		for (index in 0...cache.sources.length)
			if ((inputs.get(cache.sources[index]) ?? 0) != cache.versions[index])
				return false;
		return true;
	}

	static function sameOrder(left:Array<String>, right:Array<String>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	/** The functions `fn` takes as closures: in a session kept by the function with the store (`CLOSURE_NAMES`). */
	function closureNames(fn:IrFunction):std.collections.ReadonlyArray<String> {
		var known = stageMemos;
		return known == null ? readClosureNames(fn) : CLOSURE_NAMES.of(known).made(fn, readClosureNames);
	}

	static function readClosureNames(fn:IrFunction):std.collections.ReadonlyArray<String> {
		var body = fn.encodedBody();
		var names:Array<String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						var name = body.symbol(row).name;
						if (names.indexOf(name) < 0)
							names.push(name);
					default:
				}
				row = body.nextRow(row);
			}
		}
		return names.length == 0 ? IrScalarChoiceRead.NO_CLOSURES : names;
	}

	/** Whether `fn`'s result or an argument is a value: only such a function can be a candidate. */
	function signatureHasValue(fn:IrFunction):Bool {
		if (isValue(fn.result))
			return true;
		for (argument in fn.arguments)
			if (isValue(argument.type))
				return true;
		return false;
	}

	/** `body`'s clone for the scalar ABI, its calls rewritten, its value joins split and its value allocations replaced. */
	function specialize(body:IrBody, variant:ScalarCloneVariant):IrBody {
		var cloned = clone(body, variant), joined = withoutJoins(cloned);
		if (joined != null)
			return joined;
		rewriteCalls(cloned);
		return replaceValues(cloned);
	}

	/**
	 * Splits the joins scalar call rewriting introduces and replaces the values that need no object, before judging whether a
	 * specialized callee can keep its value arguments and result in registers.
	 */
	function replaceValues(body:IrBody):IrBody {
		var own = IrPassScratch.worker(),
			split = IrValuePhiScalarization.runBody(body, objectTable(), layoutsTable(), null, own);
		IrScalarReplacement.runBody(split, objectTable(), own, true, true);
		return split;
	}

	/**
	 * A copy of `body` with its value joins split, whatever their values are used for (`IrValuePhiScalarization.splitJoins`), its
	 * calls rewritten and its values replaced; or null when nothing is split. A value a join gives to a call is known to the call
	 * rewriting only once it is a value of its own, and only the rewritten calls show whether it needs an object: the joins of which
	 * a value still does are left whole and the rest tried again. The Wasm ABI does this on its own lanes.
	 */
	function withoutJoins(body:IrBody):Null<IrBody> {
		if (argumentsOnly || !IrValuePhiScalarization.hasValuePhi(body, objectTable()))
			return null;
		// Rewrites run on workers, so what they work with is the thread's.
		var excluded:Map<Int, Bool> = [], own = IrPassScratch.worker();
		for (_ in 0...MaxJoinRounds) {
			var edit = IrBodyEdit.openCopy(body, own.bodyBuilder);
			var attempt = edit.acquire(own.bodyBuilder),
				outputs = IrValuePhiScalarization.splitJoins(attempt, objectTable(), layoutsTable(), own,
					excluded);
			if (outputs.length == 0) {
				edit.discard();
				return null;
			}
			rewriteCalls(attempt);
			attempt = edit.adopt(replaceValues(attempt));
			var places = new IrScalarValuePlaces(attempt, name -> objectTable().get(name)), kept = false;
			for (output in outputs) {
				var row = attempt.definingRow(IrValueId.of(output));
				if (row >= 0 && attempt.opcode(row) == IrOpcode.ValueInit && !places.contains(IrValueId.of(output))) {
					excluded.set(output, true);
					kept = true;
				}
			}
			if (!kept)
				return edit.take();
			edit.discard();
		}
		return null;
	}

	/**
	 * Whether `specialized`, the clone of `body`, still makes one of the value arguments from `first` on, or its value result, as
	 * an object that is not a register place, or receives a value result from a direct call. A closure call's value result
	 * does not count: `IrScalarClosures`, which runs later, gives its type a result area when the clone exists, and a closure
	 * type it keeps boxed costs the clone no more than the original.
	 */
	function keepsValue(body:IrBody, specialized:IrBody, first:Int):Bool {
		var places = new IrScalarValuePlaces(specialized, name -> objectTable().get(name)),
			resultType = IrTypeIds.type(body.result),
			valueResult = isValue(resultType);
		for (block in 0...specialized.blockCount()) {
			var row = specialized.firstRow(block);
			while (row >= 0) {
				switch specialized.opcode(row) {
					case IrOpcode.ValueInit:
						var out = specialized.output(row),
							name = IrTypeTools.valueObjectName(specialized.valueType(out));
						for (index in first...body.argumentCount()) {
							var arg = body.argument(index);
							if (isValue(body.valueType(arg)) && (out:Int) == (arg:Int) && !places.contains(out)
								&& !onlyForeign(specialized, out))
								return true;
						}
						if (valueResult && EnumOf.enumEq(resultType, Obj(SymbolTable.intern(name)))
							&& !places.contains(out))
							return true;
					case IrOpcode.Call, IrOpcode.MethodCall:
						if (valueResult && isValue(specialized.valueType(specialized.output(row))))
							return true;
					default:
				}
				row = specialized.nextRow(row);
			}
		}
		return false;
	}

	/**
	 * Whether every row of `body` that reads `value` other than for a field is a call of another module's method
	 * (`IrInterfaceDispatch.isForeignCall`): an interface entry's path for an object of a program loaded before, the one path on
	 * which its clone makes an argument as an object again.
	 */
	static function onlyForeign(body:IrBody, value:IrValueId):Bool {
		var foreign = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var reads = false;
				for (index in 0...body.operandCount(row))
					if ((body.operand(row, index):Int) == (value:Int))
						reads = true;
				if (reads)
					switch body.opcode(row) {
						case IrOpcode.FieldGet, IrOpcode.FieldSet if ((body.operand(row, 0):Int) == (value:Int)):
						case _ if (compiler.ir.passes.objects.IrInterfaceDispatch.isForeignCall(body, row)):
							foreign = true;
						default:
							return false;
					}
				row = body.nextRow(row);
			}
		}
		return foreign;
	}

	/** The name of the clone of candidate `name` that is its `variant`. */
	static function cloneName(name:String, variant:ScalarCloneVariant):String
		return switch variant {
			case Slots: PREFIX + name;
			case Place: PINNED_PREFIX + name;
			case Updates: UPDATES_PREFIX + name;
		};

	/** The clone of candidate `name`, made the first time it is asked for. */
	function cloneOf(name:String, variant:ScalarCloneVariant):IrBody {
		var made = switch variant {
			case Slots: clones;
			case Place: pinnedClones;
			case Updates: updatingClones;
		}, known = made.get(name);
		if (known == null) {
			var candidate = variant == Place ? pinnedOf(name) : candidateOf(name);
			if (candidate == null)
				throw new InternalError('Missing scalar ABI candidate "$name"');
			known = specialize(candidate.encodedBody(), variant);
			made.set(name, known);
		}
		return known;
	}

	/**
	 * The clone of the candidate `name`, derived (`IrFunctionStages.derived`): in a session last build's while the candidate's
	 * version and what the clone read hold, and made only otherwise.
	 */
	function publish(name:String, variant:ScalarCloneVariant):IrFunction {
		var known = stageMemos, candidate = functionNamed(name);
		if (candidate == null)
			throw new InternalError('Missing scalar ABI candidate "$name"');
		final resolvedCandidate = candidate;
		return compiler.ir.pipeline.IrFunctionStages.derived(STAGE, cloneName(name, variant), this,
			inputs.get(name) ?? 0, known, scratch.bodyBuilder, reader -> {
				reader.read(ANY, "");
				reader.read(CANDIDATE, name);
				readCandidateCalls(resolvedCandidate.encodedBody(), reader);
				readLayouts(resolvedCandidate.encodedBody(), reader);
				var clone = cloneOf(name, variant);
				requestCloneCalls(clone, reader);
				IrFunction.ofOwnedBody(clone);
			});
	}

	/**
	 * The candidate `source` as a call of its clone: what a direct caller of it becomes (`applyCalls`), its value arguments read
	 * field by field and its value result made again, so the candidate's body is in the program once, in the clone, and the
	 * original keeps only its ABI, for the callers that reach it without naming it (a method table, a closure, `Dynamic`). Null
	 * when a call of the candidate with its own arguments would not go to its clone (`planCall`), as for a method that may snapshot
	 * only a fresh receiver: then the original keeps its body. A receiver-preserving clone is made only for the calls that select
	 * one (`finish`), so an original never forwards to one: that would make one for every such method. Nor does an original with
	 * a value result: it may return an object that exists already (a field, an argument), where its forwarder would make a new
	 * one from the clone's result slots on every call that reaches it.
	 */
	function forwarder(source:IrBody):Null<IrFunction> {
		if (!argumentsOnly && isValue(IrTypeIds.type(source.result)))
			return null;
		var builder = IrBodyBuilder.worker(), count = source.argumentCount(), first = source.firstRow(0);
		builder.reset();
		var where = first >= 0 ? source.position(first) : IrPosition.generated("scalar-argument");
		for (index in 0...count) {
			var argument = source.argument(index), id = IrValueId.of(index);
			builder.defineValue(id, source.valueName(argument), IrTypeIds.id(source.valueType(argument)));
			builder.addArgument(id);
		}
		var result = IrValueId.of(count);
		// A sized result is declared at its width and held in its compute type (`IrTypeTools.valueType`).
		builder.defineValue(result, "result", IrTypeIds.id(IrTypeTools.valueType(IrTypeIds.type(source.result))));
		builder.beginBlock(0);
		for (index in 0...count)
			builder.operandId(IrValueId.of(index));
		builder.row(IrOpcode.Call, result, IrSymbol.of(source.name).id, where);
		builder.operandId(result);
		builder.row(IrOpcode.Return, -1, 0, where);
		var body = builder.finishAs(source.name, source.kind, source.result, source.inlineHint, source.retention,
			source.nonNullMask & IrBody.FUNCTION_MARKS),
			plans = planCalls(body);
		if (plans.length != 1 || plans[0].variant != Slots)
			return null;
		applyCalls(body, plans);
		return IrFunction.ofOwnedBody(body);
	}

	/**
	 * `fn`, whose body is `body`, with its direct calls to candidates redirected, if it `calls` any, and the joins of the values
	 * they take split: `fn` itself when it has none.
	 */
	function rewriteFunction(fn:IrFunction, body:IrBody, calls:Bool):IrFunction {
		var joined = calls ? withoutJoins(body) : null;
		if (joined != null)
			return IrFunction.ofOwnedBody(joined);
		var plans = planCalls(body);
		if (plans.length == 0)
			return fn;
		var edited = IrBodyEdit.acquireBody(body, IrBodyBuilder.worker());
		if (edited != body)
			plans = planCalls(edited);
		applyCalls(edited, plans);
		return IrFunction.ofOwnedBody(edited);
	}

	/** Redirects the direct calls of `body`, which this stage owns, in place. */
	function rewriteCalls(body:IrBody):Void {
		var plans = planCalls(body);
		if (plans.length > 0)
			applyCalls(body, plans);
	}

	static function isValueIn(type:IrType, objects:IrObjectTable):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.get(name);
				object != null && object.isValue;
			default: false;
		};

	inline function isValue(type:IrType):Bool
		return isValueIn(type, objectTable());

	function hasScalarLayout(type:IrType):Bool {
		for (slot in slots(type))
			if (slot.isPresence)
				return false;
		return true;
	}

	inline function slots(type:IrType):Array<IrInlineValueSlot>
		return layoutsTable().slots(type);

	inline function argumentType(body:IrBody, index:Int):IrType
		return body.valueType(body.argument(index));

	/** `root` and the value fields read from it, transitively. */
	function aliasesOf(body:IrBody, root:IrValueId):Map<Int, Bool> {
		var aliases:Map<Int, Bool> = [(root:Int) => true], changed = true;
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.FieldGet) {
						var out = body.output(row);
						if (aliases.exists(body.operand(row, 0)) && isValue(body.valueType(out))
							&& !aliases.exists(out)) {
							aliases.set(out, true);
							changed = true;
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		return aliases;
	}

	/** Whether a terminator row lets one of `aliases` escape: returned (unless `valueReturn`), thrown or branched on. */
	static function terminatorEscapes(body:IrBody, row:Int, aliases:Map<Int, Bool>, valueReturn:Bool):Bool
		return switch body.opcode(row) {
			case IrOpcode.Return: !valueReturn && aliases.exists(body.operand(row, 0));
			case IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Branch,
				IrOpcode.Switch: aliases.exists(body.operand(row, 0));
			default: false;
		};

	function fieldOnly(body:IrBody, arg:IrValueId, candidates:Map<String, IrBody>):Bool {
		var aliases = aliasesOf(body, arg), valueResult = isValue(IrTypeIds.type(body.result));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator()) {
					if (terminatorEscapes(body, row, aliases, valueResult))
						return false;
					row = body.nextRow(row);
					continue;
				}
				var uses = false;
				for (index in 0...body.operandCount(row))
					if (aliases.exists(body.operand(row, index)))
						uses = true;
				if (opcode == IrOpcode.Phi && uses)
					return false;
				if (uses)
					switch opcode {
						case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))):
						case IrOpcode.FieldSet if (aliases.exists(body.operand(row, 0))
							&& !aliases.exists(body.operand(row, 1))):
						// Stored whole into another object's field of its own value type: the field is inline, so the store copies the
						// slots and nothing holds the value after it. `keepsValue` still drops the clone if it cannot write them there.
						case IrOpcode.FieldSet if (!aliases.exists(body.operand(row, 0))
							&& (body.operand(row, 1):Int) == (arg:Int)
							&& IrScalarReplacement.parentSlotTypeIsInline(body.valueType(body.operand(row, 0)),
							body.symbol(row).name, IrTypeTools.valueObjectName(body.valueType(arg)), objectTable())):
						// Another module's method, which the clone hands the value as an object (`keepsValue`).
						case IrOpcode.CallClosure if (!aliases.exists(body.operand(row, 0))
							&& compiler.ir.passes.objects.IrInterfaceDispatch.isForeignCall(body, row)):
						case IrOpcode.Call:
							var target = candidates.get(body.symbol(row).name);
							if (target == null)
								return false;
							for (index in 0...body.operandCount(row))
								if (aliases.exists(body.operand(row, index)) && !isValue(argumentType(target, index)))
									return false;
						case IrOpcode.MethodCall if (methodNames.exists(body.symbol(row).name)):
							var name = resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
							var target = name == null ? null : candidates.get(name);
							if (target == null)
								return false;
							for (index in 1...body.operandCount(row))
								if (aliases.exists(body.operand(row, index)) && !isValue(argumentType(target, index)))
									return false;
						default:
							return false;
					}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** A place receiver may be changed by aliases during a callback, so only specialize a receiver that cannot write or call out. */
	static function receiverReadOnly(body:IrBody):Bool {
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.MethodCall, IrOpcode.CallClosure,
						IrOpcode.GlobalSet,
						IrOpcode.FieldSet, IrOpcode.ArraySet, IrOpcode.MemoryStore, IrOpcode.InstanceClosure,
						IrOpcode.StaticClosure:
						return false;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** A fresh receiver is safe to snapshot when the method only reads its fields or calls other safe value resolution.
	 * The first pass discovers possible resolution; the candidate fixpoint checks every transitive receiver call.
	 */
	function receiverSnapshotOnly(body:IrBody, receiver:IrValueId, candidates:Null<Map<String, IrBody>>,
			allowWrites:Bool = false):Bool {
		var aliases = aliasesOf(body, receiver);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator()) {
					if (terminatorEscapes(body, row, aliases, false))
						return false;
					row = body.nextRow(row);
					continue;
				}
				for (input in 0...body.operandCount(row))
					if (aliases.exists(body.operand(row, input)))
						switch opcode {
							case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))):
							case IrOpcode.FieldSet if (allowWrites && aliases.exists(body.operand(row, 0))
								&& !aliases.exists(body.operand(row, 1))):
							case IrOpcode.MethodCall if (aliases.exists(body.operand(row, 0))):
								if (hasAlias(body, row, aliases))
									return false;
								var name = resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
								if (name == null || (candidates != null && !candidates.exists(name)))
									return false;
							// A field passed by value to a scalar candidate, as `a.field == b.field` passes it to the
							// field's equality: the callee takes a copy of its slots, not the receiver.
							case IrOpcode.Call:
								var target = candidates == null ? null : candidates.get(body.symbol(row).name);
								if (candidates != null && (target == null || !isValue(argumentType(target, input))))
									return false;
							default:
								return false;
						}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** Prove that a fresh value and its nested places do not escape. With a proven snapshot-only method, repeated calls
	 * to that same method are safe; otherwise retain the one-call restriction. The fresh receiver is non-null.
	 *
	 * With such a method the receiver may be a struct held in a fresh one (`text.view.get(i)`), which is as private as the value
	 * that holds it: what is proven is the holder, whose parts may each take such calls and be passed by value to a candidate,
	 * which reads their slots (`snapshots`).
	 */
	function freshReceiver(body:IrBody, receiver:IrValueId, repeatable:Bool = false):Bool {
		if (!isValue(body.valueType(receiver)))
			return false;
		if (repeatable)
			receiver = holderOf(body, receiver);
		var aliases = aliasesOf(body, receiver), fresh = false, uses = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator()) {
					if (terminatorEscapes(body, row, aliases, false))
						return false;
					row = body.nextRow(row);
					continue;
				}
				switch opcode {
					case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.Call, IrOpcode.MethodCall,
						IrOpcode.CallClosure
						if ((body.output(row):Int) == (receiver:Int)):
						fresh = true;
					default:
				}
				for (input in 0...body.operandCount(row))
					if (aliases.exists(body.operand(row, input)))
						switch opcode {
							case IrOpcode.FieldSet if (aliases.exists(body.operand(row, 0))
								&& !aliases.exists(body.operand(row, 1))):
							case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))):
							case IrOpcode.FieldSet if (repeatable && !aliases.exists(body.operand(row, 0))
								&& IrScalarReplacement.parentSlotTypeIsInline(body.valueType(body.operand(row, 0)),
								body.symbol(row).name,
								IrTypeTools.valueObjectName(body.valueType(body.operand(row, 1))),
								objectTable())):
							case IrOpcode.MethodCall if (repeatable):
								if (!snapshots(resolveMethod(body.valueType(body.operand(row, 0)),
									body.symbol(row).name),
									input))
									return false;
								uses++;
							case IrOpcode.Call if (repeatable):
								if (!snapshots(body.symbol(row).name, input))
									return false;
								uses++;
							case IrOpcode.MethodCall, IrOpcode.Call if ((body.operand(row, 0):Int) == (receiver:Int)
								&& !hasAlias(body, row, aliases)):
								uses++;
							default:
								return false;
						}
				row = body.nextRow(row);
			}
		}
		return fresh && (uses == 1 || (repeatable && uses > 1));
	}

	/** The value that holds `place` through the value fields read to reach it, or `place` itself. */
	function holderOf(body:IrBody, place:IrValueId):IrValueId {
		var definitions:Map<Int, IrValueId> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.FieldGet && isValue(body.valueType(body.output(row)))
					&& isValue(body.valueType(body.operand(row, 0))))
					definitions.set(body.output(row), body.operand(row, 0));
				row = body.nextRow(row);
			}
		}
		var holder = definitions.get(place);
		while (holder != null) {
			place = holder;
			holder = definitions.get(place);
		}
		return place;
	}

	/**
	 * Whether a call of `name` takes its argument `index` as the slots of a value read before it, and never writes the caller's: a
	 * candidate's value argument, or the receiver of a method that leaves it (`leavesReceiver`).
	 */
	function snapshots(name:Null<String>, index:Int):Bool {
		if (name == null)
			return false;
		var candidate = candidateOf(name);
		return candidate != null && index < candidate.arguments.length && isValue(candidate.arguments[index].type)
			&& (index > 0 || candidate.arguments[0].name != "this" || leavesReceiver(name));
	}

	/**
	 * A fresh place nothing else can reach gives a method that never writes its receiver what a snapshot of it would, so it may
	 * take any number of calls when each of them is to such a method, whichever. So may a place only this function reaches
	 * (`privatePlace`), whatever its other uses.
	 */
	function freshForCandidate(body:IrBody, receiver:IrValueId, name:String):Bool {
		var leaves = leavesReceiver(name);
		return freshReceiver(body, receiver, leaves) || (leaves && !argumentsOnly && privatePlace(body, receiver));
	}

	/**
	 * Whether `name` is a candidate whose receiver is `this` and that never writes it: a read-only receiver, or a snapshot-only
	 * one that is not terminal (`terminalOnly` may write it). Read by its signature: its body may be another worker's to rewrite
	 * while this stage runs in parallel.
	 */
	function leavesReceiver(name:Null<String>):Bool {
		if (name == null || terminalOnly.exists(name))
			return false;
		var candidate = candidateOf(name);
		return candidate != null && candidate.arguments.length > 0 && candidate.arguments[0].name == "this";
	}

	/** A terminal call has no surviving value place to receive its receiver mutations. Scoped disposal and a
	 * temporary value copy carry this guarantee; every call on the fresh place must agree. */
	function freshForTerminal(body:IrBody, receiver:IrValueId, name:String):Bool {
		if (!isValue(body.valueType(receiver)))
			return false;
		var aliases = aliasesOf(body, receiver), fresh = false, calls = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator()) {
					if (terminatorEscapes(body, row, aliases, false))
						return false;
					row = body.nextRow(row);
					continue;
				}
				switch opcode {
					case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.Call, IrOpcode.MethodCall,
						IrOpcode.CallClosure
						if ((body.output(row):Int) == (receiver:Int)):
						fresh = true;
					case IrOpcode.Phi:
						for (input in 0...body.operandCount(row))
							if (aliases.exists(body.operand(row, input)))
								return false;
					default:
				}
				for (input in 0...body.operandCount(row))
					if (aliases.exists(body.operand(row, input)))
						switch opcode {
							case IrOpcode.FieldSet if (aliases.exists(body.operand(row, 0))
								&& !aliases.exists(body.operand(row, 1))):
							case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))):
							case IrOpcode.MethodCall if ((body.aux(row) & 1) != 0
								&& (body.operand(row, 0):Int) == (receiver:Int)
								&& !hasAlias(body, row, aliases)
								&& resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name) == name):
								calls++;
							default:
								return false;
						}
				row = body.nextRow(row);
			}
		}
		return fresh && calls > 0;
	}

	/** Whether an operand of `row` after its first is one of `aliases`. */
	static function hasAlias(body:IrBody, row:Int, aliases:Map<Int, Bool>):Bool {
		for (index in 1...body.operandCount(row))
			if (aliases.exists(body.operand(row, index)))
				return true;
		return false;
	}

	/**
	 * A new body, the copy of `source` for the scalar ABI: each value argument (but the receiver of a `Place` variant) becomes
	 * one argument per slot, written into the value at entry. Each return gives back its leaves (`returnLeaves`): the first as the
	 * result, the others through the caller's area.
	 */
	function clone(source:IrBody, variant:ScalarCloneVariant):IrBody {
		var builder = scratch.bodyBuilder, next = source.valueLimit();
		builder.startFrom(source);
		builder.clearArguments();
		var origin = IrPosition.generated("scalar-argument");
		function define(name:String, type:IrType):IrValueId {
			var id = IrValueId.of(next++);
			builder.defineValue(id, name, IrTypeIds.id(type));
			return id;
		}
		var resultType = IrTypeIds.type(source.result),
			receiver = IrValueId.of(variant == Updates ? (source.argument(0):Int) : -1),
			updated = variant == Updates ? slots(source.valueType(receiver)) : [],
			leafTypes = returnLeaves(resultType, updated);
		// The entry rows, written once the entry block begins: opcode, output, auxiliary field, and up to two operands (-1 for none).
		var entry:Array<Int> = [];
		for (index in 0...source.argumentCount()) {
			var arg = source.argument(index), type = source.valueType(arg);
			if ((variant == Place && index == 0) || !isValue(type)) {
				builder.addArgument(arg);
				continue;
			}
			entry.push(IrOpcode.ValueInit);
			entry.push(arg);
			entry.push(0);
			entry.push(-1);
			entry.push(-1);
			for (slot in slots(type)) {
				var leaf = define(source.valueName(arg) + "." + slot.path.join("."), slot.type);
				builder.addArgument(leaf);
				var target = arg, targetType = type;
				for (position in 0...slot.path.length - 1) {
					var field = fieldOf(targetType, slot.path[position]),
						child = define(field.name, IrTypeTools.valueType(field.type));
					entry.push(IrOpcode.FieldGet);
					entry.push(child);
					entry.push(IrSymbol.of(field.name).id);
					entry.push(target);
					entry.push(-1);
					target = child;
					targetType = IrTypeTools.valueType(field.type);
				}
				entry.push(IrOpcode.FieldSet);
				entry.push(-1);
				entry.push(IrSymbol.of(slot.path[slot.path.length - 1]).id);
				entry.push(target);
				entry.push(leaf);
			}
		}
		var resultArea = IrValueId.of(-1);
		if (leafTypes.length > 1) {
			resultArea = define("$hl:results", IrHlFrameStorage.AREA);
			builder.addArgument(resultArea);
		}
		for (block in 0...source.blockCount()) {
			builder.beginBlock(source.blockId(block));
			if (block == 0) {
				var at = 0;
				while (at < entry.length) {
					if (entry[at + 3] >= 0)
						builder.operandId(IrValueId.of(entry[at + 3]));
					if (entry[at + 4] >= 0)
						builder.operandId(IrValueId.of(entry[at + 4]));
					builder.row((entry[at]:IrOpcode), entry[at + 1], entry[at + 2], origin);
					at += 5;
				}
			}
			var row = source.firstRow(block);
			while (row >= 0) {
				if (leafTypes.length == 0 || source.opcode(row) != IrOpcode.Return) {
					builder.copyRow(source, row);
					row = source.nextRow(row);
					continue;
				}
				var where = source.position(row), value = source.operand(row, 0), leaves:Array<IrValueId> = [];
				function readSlots(owner:IrValueId, all:Array<IrInlineValueSlot>):Void
					for (slot in all) {
						var current = owner, currentType = source.valueType(owner);
						for (part in slot.path) {
							var field = fieldOf(currentType, part),
								leaf = define(part, IrTypeTools.valueType(field.type));
							builder.operandId(current);
							builder.row(IrOpcode.FieldGet, leaf, IrSymbol.of(part).id, where);
							current = leaf;
							currentType = IrTypeTools.valueType(field.type);
						}
						leaves.push(current);
					}
				if (isValue(resultType))
					readSlots(value, slots(resultType));
				else if (!resultType.match(Void))
					leaves.push(value);
				readSlots(receiver, updated);
				for (slot in 1...leaves.length) {
					var offset = define("$hl:result-offset", I32), ignored = define("$hl:result-store", Void);
					builder.row(IrOpcode.ConstInt, offset, (slot - 1) * IrHlFrameStorage.SLOT_BYTES, where);
					builder.operandId(resultArea);
					builder.operandId(offset);
					builder.operandId(leaves[slot]);
					builder.row(IrOpcode.Call, ignored, IrSymbol.of(IrHlFrameStorage.AREA_STORE).id, where);
				}
				builder.operandId(leaves[0]);
				builder.row(IrOpcode.Return, -1, 0, where);
				row = source.nextRow(row);
			}
		}
		for (index in 0...source.bindingCount())
			builder.copyBinding(source, index, source.bindingValue(index));
		return builder.finishAs(cloneName(source.name, variant), ScalarArguments(source.name, source.kind),
			leafTypes.length > 0 ? IrTypeIds.id(leafTypes[0]) : source.result, source.inlineHint, Reachable,
			source.nonNullMask & IrBody.FUNCTION_MARKS);
	}

	/**
	 * The types of what a clone gives back one by one: the slots of a value `result`, or with `updated` receiver slots any other
	 * result, then those slots. Empty when the clone returns as its candidate does.
	 */
	function returnLeaves(result:IrType, updated:Array<IrInlineValueSlot>):Array<IrType> {
		var leaves:Array<IrType> = [];
		if (isValue(result))
			for (slot in slots(result))
				leaves.push(slot.type);
		else if (updated.length > 0 && !result.match(Void))
			leaves.push(result);
		for (slot in updated)
			leaves.push(slot.type);
		return leaves;
	}

	/**
	 * The direct calls of `body` to redirect to a clone, in row order, decided on the body as it is: a closure call to a known
	 * candidate, a method call that resolves to one, or a call of one.
	 */
	function planCalls(body:IrBody):Array<ScalarCallPlan> {
		var plans:Array<ScalarCallPlan> = [];
		var closures:Null<Map<Int, {name:String, receiver:Null<IrValueId>}>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						var sym = body.symbol(row), symId = sym.symbolId();
						if (candidates.exists(symId) || pinnedCandidates.exists(symId)) {
							if (closures == null)
								closures = [];
							closures.set(body.output(row), {
								name: sym.name,
								receiver: body.opcode(row) == IrOpcode.InstanceClosure ? body.operand(row, 0) : null
							});
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call, IrOpcode.MethodCall, IrOpcode.CallClosure:
						var plan = planCall(body, block, row, closures);
						if (plan != null)
							plans.push(plan);
					default:
				}
				row = body.nextRow(row);
			}
		}
		return plans;
	}

	function planCall(body:IrBody, block:Int, row:Int,
			closures:Null<Map<Int, {name:String, receiver:Null<IrValueId>}>>):Null<ScalarCallPlan> {
		var terminalFresh = false, check = false, updates = false, name = "", arguments:Array<IrValueId>;
		var provenance = body.position(row);
		switch body.opcode(row) {
			case IrOpcode.CallClosure if (closures != null && closures.exists(body.operand(row, 0))):
				var binding = closures.get(body.operand(row, 0));
				if (binding == null)
					return null;
				name = binding.name;
				arguments = [];
				if (binding.receiver != null)
					arguments.push(binding.receiver);
				for (index in 1...body.operandCount(row))
					arguments.push(body.operand(row, index));
			case IrOpcode.MethodCall if (methodNames.exists(body.symbol(row).name)):
				var receiver = body.operand(row, 0),
					resolved = resolveMethod(body.valueType(receiver), body.symbol(row).name);
				if (resolved == null || (!hasCandidate(resolved) && !hasPinned(resolved)))
					return null;
				if (terminalOnly.exists(resolved) && (body.aux(row) & 1) != 0)
					terminalFresh = freshForTerminal(body, receiver, resolved);
				var ordinaryFresh = !terminalOnly.exists(resolved) && freshForCandidate(body, receiver, resolved);
				updates = !terminalFresh && mayUpdate(body, receiver, resolved);
				if (((argumentsOnly || freshOnly.exists(resolved))
					&& !hasPinned(resolved)
					&& !terminalFresh
					&& !ordinaryFresh
					&& !updates
					&& !(argumentsOnly
					&& !terminalOnly.exists(resolved)
					&& safeArrayEquality(provenance, body))))
					return null;
				// A struct receiver is never null (its nullable form is another type), as the inliner's expansion assumes:
				// a check would only keep a fresh value alive past its construction.
				check = !argumentsOnly && !terminalFresh && !ordinaryFresh && !isValue(body.valueType(receiver));
				name = resolved;
				arguments = [];
				for (index in 0...body.operandCount(row))
					arguments.push(body.operand(row, index));
			case IrOpcode.Call:
				var sym = body.symbol(row), symId = sym.symbolId();
				if (!candidates.exists(symId) && !pinnedCandidates.exists(symId))
					return null;
				name = sym.name;
				arguments = [for (index in 0...body.operandCount(row)) body.operand(row, index)];
				updates = arguments.length > 0 && mayUpdate(body, arguments[0], name);
			default:
				return null;
		}
		var qualifies = (hasCandidate(name) || hasPinned(name))
			&& (hasPinned(name)
			|| !freshOnly.exists(name)
			|| terminalFresh
			|| updates
			|| (!terminalOnly.exists(name)
			&& arguments.length > 0
			&& freshForCandidate(body, arguments[0], name))
			|| (argumentsOnly
			&& !terminalOnly.exists(name)
			&& safeArrayEquality(provenance, body)))
			&& (!argumentsOnly
			|| terminalFresh
			|| (!terminalOnly.exists(name)
			&& (safeArrayEquality(provenance, body)
			|| freshValueArguments(body, row, arguments))));
		if (!qualifies)
			return null;
		var pinned = !updates && hasPinned(name)
			&& (!hasCandidate(name)
			|| (freshOnly.exists(name)
			&& !terminalFresh
			&& arguments.length > 0
			&& (terminalOnly.exists(name) || !freshForCandidate(body, arguments[0], name))));
		return {
			block: block,
			row: row,
			check: check,
			name: name,
			variant: updates ? Updates : pinned ? Place : Slots,
			arguments: arguments
		};
	}

	/**
	 * Whether a call of the candidate `name` on `receiver`, a method that writes its receiver, may take the receiver's slots and give
	 * them back (`Updates`): only this function can reach the receiver's place, so nothing sees that the callee works on a copy.
	 * An exception out of the callee would leave the place as it was, which only a handler here could see.
	 */
	function mayUpdate(body:IrBody, receiver:IrValueId, name:String):Bool {
		if (argumentsOnly || !updatable.exists(name) || !hasCandidate(name)
			|| body.mayContain(IrOpcode.BeginTry))
			return false;
		var type = body.valueType(receiver);
		return isValue(type) && slots(type).length <= MaxUpdatedSlots && privatePlace(body, receiver);
	}

	/**
	 * Whether `place`, a value or a value field of one, is in a value this function made or was returned, which nothing else can
	 * reach: it is used only for its fields, returned, copied into a field that holds it inline, or passed to a candidate, which
	 * takes slots, or as an object lets no argument escape (`fieldOnly`).
	 */
	function privatePlace(body:IrBody, place:IrValueId):Bool {
		var root = place, home = body.definingRow(root);
		while (home >= 0 && body.opcode(home) == IrOpcode.FieldGet && isValue(body.valueType(body.operand(home, 0)))) {
			root = body.operand(home, 0);
			home = body.definingRow(root);
		}
		if (home < 0)
			return false;
		switch body.opcode(home) {
			case IrOpcode.ValueInit, IrOpcode.Call, IrOpcode.MethodCall, IrOpcode.CallClosure:
			default:
				return false;
		}
		var aliases = aliasesOf(body, root);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				for (index in 0...body.operandCount(row)) {
					var used = body.operand(row, index);
					if (!aliases.exists(used))
						continue;
					var allowed = switch opcode {
						case IrOpcode.FieldGet, IrOpcode.Return: true;
						case IrOpcode.FieldSet: index == 0
							|| IrScalarReplacement.parentSlotTypeIsInline(body.valueType(body.operand(row, 0)),
							body.symbol(row).name, IrTypeTools.valueObjectName(body.valueType(used)), objectTable());
						case IrOpcode.Call: takesSlots(body.symbol(row).name, index);
						case IrOpcode.MethodCall:
							var name = resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
							name != null && takesSlots(name, index);
						default: false;
					};
					if (!allowed)
						return false;
				}
				row = body.nextRow(row);
			}
		}
		return true;
	}

	/** Whether `name` is a candidate whose argument `index` is a value: read by its signature, as `leavesReceiver` is. */
	function takesSlots(name:String, index:Int):Bool {
		var candidate = candidateOf(name);
		return candidate != null && index < candidate.arguments.length && isValue(candidate.arguments[index].type);
	}

	/**
	 * Replaces each planned call of `body` by the call of its clone: value arguments read field by field, a reference per result
	 * slot, and the value result made again from them.
	 */
	function applyCalls(body:IrBody, plans:Array<ScalarCallPlan>):Void {
		inline function fresh(name:String, type:IrType):IrValueId
			return body.newValue(name, body.typeId(type));
		var constants:Map<Int, IrValueId> = [];
		for (plan in plans) {
			var block = plan.block,
				row = plan.row,
				where = body.position(row),
				out = body.output(row),
				arguments = plan.arguments;
			inline function emit(opcode:IrOpcode, output:IrValueId, aux:Int):Void
				body.linkBefore(block, row, body.endRow(opcode, output, aux, where));
			if (plan.check) {
				body.beginRow();
				body.pushOperand(arguments[0]);
				emit(IrOpcode.NullCheck, IrValueId.of(-1), 0);
			}
			// The target's signature, not its body, which may be another worker's to rewrite while this stage runs in parallel.
			var target = plan.variant == Place ? pinnedOf(plan.name) : candidateOf(plan.name),
				expanded:Array<IrValueId> = [];
			if (target == null)
				throw new InternalError('Missing scalar call target "${plan.name}"');
			for (index in 0...arguments.length) {
				var arg = arguments[index];
				if ((plan.variant == Place && index == 0) || !isValue(target.arguments[index].type)) {
					expanded.push(arg);
					continue;
				}
				var argName = body.valueName(arg), argType = body.valueType(arg);
				for (slot in slots(argType)) {
					var current = arg, currentType = argType;
					for (part in slot.path) {
						var field = fieldOf(currentType, part),
							leaf = fresh(argName + "." + part, IrTypeTools.valueType(field.type));
						body.beginRow();
						body.pushOperand(current);
						emit(IrOpcode.FieldGet, leaf, IrSymbol.of(part).id);
						current = leaf;
						currentType = IrTypeTools.valueType(field.type);
					}
					expanded.push(current);
				}
			}
			var targetResult = target.result,
				updated = plan.variant == Updates ? slots(body.valueType(arguments[0])) : [],
				leafTypes = returnLeaves(targetResult, updated),
				area = IrValueId.of(-1);
			if (leafTypes.length > 1) {
				var size = IrHlFrameStorage.entryConstant(body, constants,
					(leafTypes.length - 1) * IrHlFrameStorage.SLOT_BYTES);
				area = fresh("$hl:result-area", IrHlFrameStorage.AREA);
				body.beginRow();
				body.pushOperand(size);
				emit(IrOpcode.Call, area, IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id);
				expanded.push(area);
			}
			// A result that is no value is the first leaf, and the call's own output.
			var valueResult = isValue(targetResult),
				plain = leafTypes.length == 0 || (!valueResult && !targetResult.match(Void)),
				firstLeaf = plain ? out : fresh("$hl:result-leaf", leafTypes[0]),
				nextLeaf = plain ? 1 : 0;
			body.beginRow();
			for (value in expanded)
				body.pushOperand(value);
			emit(IrOpcode.Call, firstLeaf, IrSymbol.of(cloneName(plan.name, plan.variant)).id);
			/** Writes the next leaves of the result to the slots of the value `owner`. */
			function writeSlots(owner:IrValueId, all:Array<IrInlineValueSlot>):Void {
				var ownerType = body.valueType(owner);
				for (slot in all) {
					var index = nextLeaf++,
						leaf = index == 0 ? firstLeaf : fresh("$hl:result-leaf", slot.type),
						current = owner,
						currentType = ownerType;
					if (index > 0) {
						var offset = IrHlFrameStorage.entryConstant(body, constants,
							(index - 1) * IrHlFrameStorage.SLOT_BYTES);
						body.beginRow();
						body.pushOperand(area);
						body.pushOperand(offset);
						emit(IrOpcode.Call, leaf, IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id);
					}
					for (position in 0...slot.path.length - 1) {
						var field = fieldOf(currentType, slot.path[position]),
							child = fresh(field.name, IrTypeTools.valueType(field.type));
						body.beginRow();
						body.pushOperand(current);
						emit(IrOpcode.FieldGet, child, IrSymbol.of(field.name).id);
						current = child;
						currentType = IrTypeTools.valueType(field.type);
					}
					body.beginRow();
					body.pushOperand(current);
					body.pushOperand(leaf);
					emit(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(slot.path[slot.path.length - 1]).id);
				}
			}
			if (valueResult && leafTypes.length > 0) {
				body.beginRow();
				emit(IrOpcode.ValueInit, out, 0);
				writeSlots(out, slots(targetResult));
			} else if (!plain) {
				body.beginRow();
				emit(IrOpcode.ConstVoid, out, 0);
			}
			if (plan.variant == Updates)
				writeSlots(arguments[0], updated);
			body.removeRow(block, row);
		}
	}

	/**
	 * The Wasm scalar ABI reads fields at the call site. Only an unaliased value is stable there; other arguments retain their
	 * owning snapshots until the backend can preserve their evaluation point. A parameter of the function read by its first row
	 * is stable too: it is the function's own copy (value classes are copied when bound), and nothing ran before the read, as in
	 * a candidate's forwarder (`forwarder`).
	 */
	function freshValueArguments(body:IrBody, row:Int, arguments:Array<IrValueId>):Bool {
		var first = row == body.firstRow(0);
		for (argument in arguments)
			if (isValue(body.valueType(argument)) && !freshReceiver(body, argument)
				&& !(first && isParameter(body, argument)))
				return false;
		return true;
	}

	static function isParameter(body:IrBody, value:IrValueId):Bool {
		for (index in 0...body.argumentCount())
			if ((body.argument(index):Int) == (value:Int))
				return true;
		return false;
	}

	function safeArrayEquality(position:IrPosition, body:IrBody):Bool
		return IrProviders.isValueEquality(body.kind) || position.generatedReason() == "value-array-index-equality";

	function fieldOf(type:IrType, name:String):IrObjectField {
		var objectName = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError("Invalid scalar field owner");
		};
		var object = objectTable().get(objectName);
		if (object != null)
			for (field in object.fields)
				if (field.name == name)
					return field;
		throw new InternalError('Missing scalar field $objectName.$name');
	}

	function resolveMethod(type:IrType, method:String):Null<String> {
		var name = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		var root = objectTable().get(name);
		if (root == null)
			return null;
		var methodRes = resolutionTable();
		if (root.isValue)
			return methodRes.find(name, method);
		return methodRes.uniqueImplementationReadOnly(name, method);
	}
}

/** What the choice of scalar ABI candidates reads of a function (`IrScalarArguments.choiceRead`). */
class IrScalarChoiceRead {
	/** The function itself when it may be a candidate: the choice reads all of it. */
	public final whole:Null<IrFunction>;

	@:processWide("an empty list, only ever read")
	public static final NO_CLOSURES:std.collections.ReadonlyArray<String> = [];

	/** The functions it takes as closures. */
	public final closures:std.collections.ReadonlyArray<String>;

	public function new(whole:Null<IrFunction>, closures:std.collections.ReadonlyArray<String>) {
		this.whole = whole;
		if (closures.length == 0)
			closures = NO_CLOSURES;
		this.closures = closures;
	}

	public static function same(left:IrScalarChoiceRead, right:IrScalarChoiceRead):Bool
		return left.whole == right.whole && IrObjectTools.sameNames(left.closures, right.closures);

	/** Whether the choice reads nothing of the function: it may not be a candidate and takes no closure. */
	public static function inert(value:IrScalarChoiceRead):Bool
		return value.whole == null && value.closures.length == 0;

	/** Writes the function the choice reads whole by its version: the store's own function after a restart (`read`). */
	public static function write(value:IrScalarChoiceRead, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var whole = value.whole;
		table.version(whole == null ? 0 : whole.version, output);
		output.int(value.closures.length);
		for (name in value.closures)
			output.text(name);
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrScalarChoiceRead {
		var whole = table.loadedFunction(input);
		return new IrScalarChoiceRead(whole, [for (_ in 0...input.int()) input.text()]);
	}
}
