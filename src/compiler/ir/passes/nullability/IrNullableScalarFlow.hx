package compiler.ir.passes.nullability;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.analysis.IrNonNullFacts;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.IrFunction.IrNullableScalarRole;
import compiler.ir.reuse.IrResultCodec.IrStepCodec;
import compiler.ir.reuse.IrStepKey;
import runtime.EnumOf;

/**
 * Keep nonescaping nullable scalars in presence/payload SSA form across control-flow joins. Runs on bodies
 * (docs/design/IR_CORE_COLUMNS.md), per function (`IrFunctionPass`): each function is read as its body, and one that changes is
 * rebuilt into a body this pass owns, so a function nothing changes stays the same object.
 *
 * The candidates are chosen over the whole program: a function some of whose nullable scalar arguments it can take split, or, on
 * whose nullable scalar result it can return split (ADR 0023). Each has a specialization (`SPLIT_PREFIX`) that takes those
 * arguments as a flag and a payload and returns that result's flag and payload as the target returns several values
 * (`NullableScalarResults`); the function itself stays, boxed, for the calls that do not resolve to it. A result is split
 * only when every value the function returns is split in it, so a caller that needs the box makes it where the function would
 * have, and no value is boxed again. The rewrite of a function reads whether there is any candidate (`ANY`) and then, for each
 * function it calls, whether it is a candidate and what its specialization splits (`CANDIDATE`), and asks for the helpers it
 * calls. The choice stays the whole fixpoint, kept as a session step (`CHOICE`): its rewrites, not its run, are what scale with
 * the program, and they read it per callee. A method call whose receiver's class and every subclass run one method
 * (`RESOLVE`) calls it as a function does: a method with value defaults is reached through its dispatch entry, which takes
 * them nullable (`DefaultArguments`), and an explicit argument there would otherwise be boxed. A call of an overridden one is
 * a call of its class's entry by now (`IrInterfaceDispatch`), a function like any other. The candidates' specializations and the helpers are made in `finish`
 * (`IrFunctionStages.derived`), so a session reuses them too.
 */
/** The candidates `IrNullableScalarFlow` chose, by name, and the helpers their analysis called for, by name. */
private typedef NullableScalarChoice = {
	final candidates:Map<String, Int>;
	final helpers:Map<String, NullableScalarHelper>;
}

/** A helper the flow's rewrites call (`IrNullableScalarFlow.helperName` names it): its role for its scalar. */
typedef NullableScalarHelper = {
	final role:IrNullableScalarRole;
	final scalar:IrType;
}

/** How a specialization returns its result split, the target's own way to return several values from a direct call. */
enum NullableScalarResults {
	/** It does not: every result stays boxed. */
	Boxed;

	/** Through a result area of the caller's frame (`IrHlFrameStorage.RESULT_AREA`), as HashLink returns a struct. */
	ResultArea;

	/** As a value of the result's pair type (`resultObjectName`), which Wasm returns as one result per field. */
	ValuePair;
}

class IrNullableScalarFlow extends IrFunctionPass {
	public static inline final PREFIX = "$nullable-scalar:require:";
	public static inline final EQUAL_PREFIX = "$nullable-scalar:equal:";
	/** A candidate's specialization, which takes its split arguments and returns its split result as the shape says. */
	public static inline final SPLIT_PREFIX = "$nullable-scalar:split:";

	/**
	 * A nullable scalar made of a flag and a payload, read from a field stored split (`splitFields`): a value this flow splits
	 * back into its operands, else a call that boxes.
	 */
	public static inline final MAKE_PREFIX = "$nullable-scalar:make:";

	/** The payload of a nullable scalar, or zero when it is null, stored into a split field: its payload when split. */
	public static inline final PAYLOAD_PREFIX = "$nullable-scalar:payload:";

	static inline final STAGE = "nullable-scalar-flow";

	/**
	 * The candidates the stage chose, by name, and the helpers their analysis called for: a session's step that reads all of each
	 * function that may be a candidate (its summary of a function is the function). Calls resolve by name and method tables,
	 * independently of provider rows.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE = new IrStepKey<IrNullableCandidateRead, NullableScalarChoice>("nullable-scalar-choice",
		IrNullableCandidateRead.same,
		new IrStepCodec<IrNullableCandidateRead, NullableScalarChoice>(IrNullableCandidateRead.write,
		IrNullableCandidateRead.read,
		writeChoice, readChoice), null, null, read -> read.candidate == null, IgnoresProviders, IgnoresMethods);

	/** The summary of a function with a nullable scalar argument and another result, which may be a candidate. */
	static inline final MAY_BE_CANDIDATE = 1;

	/**
	 * The fact of a function by name: 0 when it is not a candidate, else what a call of it reads of the choice, its arity, its
	 * shape and its result type, interned.
	 */
	public static inline final CANDIDATE = 0;

	/** The fact of a method call, keyed by its receiver's class and the method: the function every such receiver runs. */
	public static inline final RESOLVE = 1;

	/**
	 * The fact of the choice as a whole, by the empty key: 1 when there is any candidate, else 0. A rewrite reads it before any
	 * call's `CANDIDATE` or `RESOLVE`, and reads neither while there is none.
	 */
	public static inline final ANY = 2;

	// The helper kinds (`request`).
	public static inline final REQUIRE = 0;
	public static inline final EQUAL = 1;
	public static inline final MAKE = 2;
	public static inline final PAYLOAD = 3;

	/** In a candidate's shape: its specialization returns the result split. */
	static inline final RESULT = 1;

	/** The most arguments a shape tells apart: the bits above `RESULT`. */
	static inline final SHAPE_ARGUMENTS = 29;

	/** Whether the shape `shape` splits argument `index`. */
	public static inline function splitsArgument(shape:Int, index:Int):Bool
		return index < SHAPE_ARGUMENTS && shape & (2 << index) != 0;

	/** Whether the shape `shape` returns the result split. */
	public static inline function splitsResult(shape:Int):Bool
		return shape & RESULT != 0;

	final program:IrProgram;
	final scratch:IrPassScratch;
	final stageMemos:Null<IrStageMemos>;
	final checks:Bool;
	final candidates = new SymbolMap<IrFunction>();
	final orderedCandidates:Array<IrFunction> = [];

	/** By candidate's symbol, what its specialization splits (`splitsArgument`, `splitsResult`). */
	final shapes = new SymbolMap<Int>();

	final helpers:Map<String, NullableScalarHelper> = [];

	/** How a result comes back split, if it does. */
	final results:NullableScalarResults;

	/** The stage's input by name, given in `prepare`. */
	var names:Null<IrFunctionIndex> = null;
	var originals:Array<IrFunction> = [];
	var flow:Null<IrBodyNullableScalars> = null;

	/** By candidate's symbol, the version of the function its specialization is made from. */
	final inputs = new SymbolMap<Int>();

	var choiceKept = false;

	/** Whether there is any candidate, set once they are chosen (`ANY`). */
	var anyCandidate = false;

	public function new(program:IrProgram, scratch:IrPassScratch, stageMemos:Null<IrStageMemos>, checks:Bool,
			results:NullableScalarResults) {
		this.program = program;
		this.results = results;
		this.scratch = scratch;
		this.stageMemos = stageMemos;
		this.checks = checks;
	}

	var methods:Null<IrMethodResolution> = null;

	/** The function a call of `method` runs on every receiver of class `name`, or null when subclasses differ. */
	function resolveMethod(name:String, method:String):Null<String> {
		var resolution = methods;
		if (resolution == null)
			methods = resolution = IrMethodResolution.ofProgram(program);
		var root = resolution.object(name);
		if (root == null)
			return null;
		return root.isValue ? resolution.find(name, method) : resolution.uniqueImplementationReadOnly(name, method);
	}

	/** Fast `SymbolId` + `IrSymbol` variant of `resolveMethod` (zero string hashing). */
	function resolveMethodById(typeId:SymbolId, methodSym:IrSymbol):Null<String> {
		var resolution = methods;
		if (resolution == null)
			methods = resolution = IrMethodResolution.ofProgram(program);
		var root = resolution.objectById(typeId);
		if (root == null)
			return null;
		return root.isValue ? resolution.findById(typeId, methodSym.name)
			: resolution.uniqueImplementationReadOnlyById(typeId, methodSym);
	}

	/**
	 * Rewrites `program`'s functions, reading them as bodies, without a memo: a function that changes becomes its edited body,
	 * owned by the next stage (`IrFunction.ofOwnedBody`).
	 */
	public static function rewrite(program:IrProgram, ?scratch:IrPassScratch, ?results:NullableScalarResults):Void {
		program.functions = IrFunctionStages.apply(STAGE,
			new IrNullableScalarFlow(program, scratch == null ? new IrPassScratch() : scratch, null, false,
			results ?? Boxed),
			program.functions);
	}

	function analysis():IrBodyNullableScalars {
		var known = flow;
		if (known == null)
			throw new InternalError("The nullable scalar flow is not prepared");
		return known;
	}

	override public function summarize(fn:IrFunction):Int {
		switch fn.kind {
			case NullableScalarArguments(_), NullableScalar(_, Make | Payload):
				return 0;
			default:
		}
		if (inner(fn.result) != null)
			return results != Boxed ? MAY_BE_CANDIDATE : 0;
		for (arg in fn.arguments)
			if (inner(arg.type) != null)
				return MAY_BE_CANDIDATE;
		return 0;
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
	 * The candidates, from the functions whose summaries say they may be one: those every caller can pass split, read from their
	 * bodies. In a session the choice is the step `CHOICE`, kept while those functions are the same.
	 */
	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		originals = functions;
		this.names = names;
		var known = stageMemos,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrNullableCandidateRead, NullableScalarChoice>> = null,
			kept:Null<NullableScalarChoice> = null;
		if (known != null) {
			var step = CHOICE.of(known);
			// The choice reads nothing of the program but the functions that may be candidates, so a changed one is chosen again.
			kept = step.kept(known.database, program, functions, [], [], candidateRead, stageRun);
			memo = step;
		}
		var made = new IrBodyNullableScalars(scratch, candidates, shapes, helpers, this);
		flow = made;
		if (kept != null) {
			choiceKept = true;
			for (index in 0...functions.length) {
				if (summaries[index] & MAY_BE_CANDIDATE == 0)
					continue;
				var fn = functions[index], shape = kept.candidates.get(fn.name);
				if (shape != null) {
					var id = fn.symbol.symbolId();
					candidates.set(id, fn);
					orderedCandidates.push(fn);
					shapes.set(id, shape);
				}
			}
			for (name => helper in kept.helpers)
				helpers.set(name, helper);
			if (checks) {
				var now:Map<String, NullableScalarHelper> = [], nowShapes = new SymbolMap<Int>();
				choose(functions, summaries, new SymbolMap<IrFunction>(), nowShapes, now, null);
				if (!sameShapes(nowShapes, shapes) || !sameNames(now, helpers))
					throw new InternalError('--check-reuse: the nullable scalar flow reused a choice that differs from choosing now');
			}
		} else {
			if (memo != null && known != null)
				memo.begin(known.database);
			choose(functions, summaries, candidates, shapes, helpers, memo);
			for (fn in functions)
				if (candidates.exists(fn.symbol.symbolId()))
					orderedCandidates.push(fn);
			if (memo != null && known != null)
				memo.end(known.database, {candidates: shapesByName(), helpers: helpers.copy()});
		}
		if (known != null)
			for (fn in candidates)
				inputs.set(fn.symbol.symbolId(), fn.version);
		anyCandidate = orderedCandidates.length > 0;
	}

	/** `shapes` by the candidates' names, as the kept choice holds them (`NullableScalarChoice`). */
	function shapesByName():Map<String, Int> {
		var byName:Map<String, Int> = [];
		for (id => shape in shapes)
			byName.set(id.name(), shape);
		return byName;
	}

	static function writeChoice(choice:NullableScalarChoice, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var candidates = [for (name in choice.candidates.keys()) name],
			helpers = [for (name in choice.helpers.keys()) name];
		std.Comparison.sort(candidates);
		std.Comparison.sort(helpers);
		output.int(candidates.length);
		for (name in candidates) {
			output.text(name);
			output.int(choice.candidates.get(name) ?? 0);
		}
		output.int(helpers.length);
		for (name in helpers) {
			var helper = choice.helpers.get(name);
			if (helper == null)
				throw new InternalError('the nullable scalar choice lost its helper $name');
			output.text(name);
			output.int(requestOf(helper.role));
			output.int(table.typeIndex(helper.scalar));
		}
	}

	static function readChoice(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):NullableScalarChoice {
		var candidates:Map<String, Int> = [], helpers:Map<String, NullableScalarHelper> = [];
		for (_ in 0...input.int()) {
			var name = input.text();
			candidates.set(name, input.int());
		}
		for (_ in 0...input.int()) {
			var name = input.text(), role = roleOf(input.int());
			helpers.set(name, {role: role, scalar: table.typeAt(input.int())});
		}
		return {candidates: candidates, helpers: helpers};
	}

	/** What the choice reads of `fn`: all of it when it may be a candidate (`summarize`), else nothing. */
	function candidateRead(fn:IrFunction):IrNullableCandidateRead
		return summarize(fn) & MAY_BE_CANDIDATE != 0 ? new IrNullableCandidateRead(fn) : IrNullableCandidateRead.NONE;

	/**
	 * Chooses into `chosen` the candidates among `functions` (by their summaries), and into `shapes` what each one's
	 * specialization splits; the helpers their analysis calls for go to `needs`. Each starts splitting every nullable scalar
	 * argument and its result, and loses what its analysis rejects until nothing changes: a function left splitting nothing is
	 * no candidate. In a session each candidate is read through `memo`, the choice's step.
	 */
	function choose(functions:Array<IrFunction>, summaries:Array<Int>, chosen:SymbolMap<IrFunction>,
			shapes:SymbolMap<Int>, needs:Map<String, NullableScalarHelper>,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrNullableCandidateRead, NullableScalarChoice>>):Void {
		// Whether a function may be a candidate is read of every function: it changes with the signature.
		for (index in 0...functions.length) {
			if (memo != null)
				memo.summary(functions[index]);
			if (summaries[index] & MAY_BE_CANDIDATE != 0) {
				var fn = functions[index], shape = results != Boxed && inner(fn.result) != null ? RESULT : 0;
				for (argument in 0...fn.arguments.length)
					if (argument < SHAPE_ARGUMENTS && inner(fn.arguments[argument].type) != null)
						shape |= 2 << argument;
				if (shape != 0) {
					var id = fn.symbol.symbolId();
					chosen.set(id, fn);
					shapes.set(id, shape);
				}
			}
		}
		var analysis = new IrBodyNullableScalars(scratch, chosen, shapes, needs, this),
			changed = true;
		while (changed) {
			changed = false;
			for (fn in [for (fn in chosen) fn]) {
				var shape = analysis.analyzeShape(fn.encodedBody()), id = fn.symbol.symbolId();
				if (shape != shapes.get(id)) {
					changed = true;
					if (shape == 0) {
						chosen.remove(id);
						shapes.remove(id);
					} else
						shapes.set(id, shape);
				}
			}
		}
	}

	static function sameShapes(left:SymbolMap<Int>, right:SymbolMap<Int>):Bool {
		for (id => shape in left)
			if (right.get(id) != shape)
				return false;
		for (id in right.keys())
			if (!left.exists(id))
				return false;
		return true;
	}

	static function sameNames<T>(left:Map<String, T>, right:Map<String, T>):Bool {
		for (name in left.keys())
			if (!right.exists(name))
				return false;
		for (name in right.keys())
			if (!left.exists(name))
				return false;
		return true;
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameT = stage.sameTables(program);
		return sameT && !signaturesChanged && choiceKept;
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind == ANY)
			return anyCandidate ? 1 : 0;
		if (kind == RESOLVE) {
			var known = stageMemos, parts = key.splitOnce("\u0001") ?? {before: "", after: key};
			return known == null ? 0 : known.stageFacts.intern(resolveMethod(parts.before,
				parts.after) ?? "");
		}
		var keyId = SymbolTable.known(key), called = keyId.isNone() ? null : candidates.get(keyId), known = stageMemos;
		if (called == null)
			return 0;
		// A call of a candidate reads its arity, its shape and, for a split result, the scalar it returns.
		return known == null ? IrStageFacts.UNKNOWN : known.stageFacts.intern(called.arguments.length + " "
			+ shapes.get(keyId) + " " + IrTypeIdentity.text(called.result));
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (stageMemos == null || reader.isRecording()) {
			var workerScratch = IrPassScratch.worker();
			var workerFlow = new IrBodyNullableScalars(workerScratch, candidates, shapes, helpers, this);
			workerFlow.reader = reader;
			return rewritten(workerFlow, fn, workerScratch.bodyBuilder, false);
		}
		var flow = analysis();
		flow.reader = reader;
		var result = rewritten(flow, fn, scratch.bodyBuilder, false);
		flow.reader = null;
		return result;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		helpers.set(helperName(kind, type), {role: roleOf(kind), scalar: type});

	/** The role of the helper a request of `kind` asks for. */
	public static function roleOf(kind:Int):IrNullableScalarRole
		return switch kind {
			case REQUIRE: Require;
			case EQUAL: Equal;
			case MAKE: Make;
			case PAYLOAD: Payload;
			default: throw new InternalError('Invalid nullable scalar helper request $kind');
		};

	/** The request kind that asks for the helper of `role`. */
	static function requestOf(role:IrNullableScalarRole):Int
		return switch role {
			case Require: REQUIRE;
			case Equal: EQUAL;
			case Make: MAKE;
			case Payload: PAYLOAD;
			case Normalize(_, _): throw new InternalError("The nullable scalar flow asks for no normalizer");
		};

	public static function helperName(kind:Int, type:IrType):String
		return switch kind {
			case MAKE: fieldHelperName(true, type);
			case PAYLOAD: fieldHelperName(false, type);
			case EQUAL: EQUAL_PREFIX + IrTypeIdentity.text(type);
			default: PREFIX + IrTypeIdentity.text(type);
		};

	override public function finishAppends():Bool
		return true;

	/**
	 * The candidates' specializations, then the helpers the specializations and rewrites asked for that the program has not got: in a
	 * session last build's list itself while the choice, the objects, each candidate's version and shape and the helpers asked for are
	 * the same (`IrStageMemos.nullableScalarFlowFinishCache`), its derived memos held.
	 */
	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		var memos = stageMemos,
			cache = choiceKept && memos != null ? memos.nullableScalarFlowFinishCache.active(checks) : null,
			input = this.names;
		if (cache != null && memos != null && cachedFinishHolds(cache, input)) {
			if (cache.derivedSlots.length > 0) {
				var derivedKind = memos.sharedStage("ir-derived", true).functions, db = memos.database;
				for (slot in cache.derivedSlots)
					derivedKind.hold(db, slot);
			}
			return cache.appended;
		}
		var appended:Array<IrFunction> = [], builder = scratch.bodyBuilder;
		if (orderedCandidates.length > 0) {
			var flow = analysis();
			for (fn in orderedCandidates) {
				var inputVersion = inputs.get(fn.symbol.symbolId()) ?? 0;
				appended.push(IrFunctionStages.derived(STAGE,
					specializationOf(fn.name), this, inputVersion, memos,
					builder, reader -> {
						flow.reader = reader;
						var made = rewritten(flow, fn, builder, true);
						flow.reader = null;
						made;
					}));
			}
		}
		// Listed only now: a specialization above requests the require and equality helpers its body calls. A split field's
		// make and payload helpers are assembled with the program (`fieldHelpers`) when a field needs them.
		var names = [for (name in helpers.keys()) if (input == null || !input.exists(name)) name];
		std.Comparison.sort(names);
		for (name in names) {
			var request = helpers.get(name);
			if (request != null)
				appended.push(IrFunctionStages.derived(STAGE, name, this, IrFunctionStages.FROM_NAME, memos, builder,
					_ -> helper(name, request)));
		}
		if (choiceKept && memos != null && !checks) {
			var derivedQueries = memos.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				derivedSlots:Array<Int> = [];
			for (fn in appended) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey(STAGE, fn.symbol.functionKey()));
				if (slot >= 0)
					derivedSlots.push(slot);
			}
			memos.nullableScalarFlowFinishCache.set({
				results: results,
				objectsIn: program.objects.copy(),
				candidateNames: [for (fn in orderedCandidates) fn.name],
				candidateVersions: [for (fn in orderedCandidates) inputs.get(fn.symbol.symbolId()) ?? 0],
				candidateShapes: [for (fn in orderedCandidates) shapes.get(fn.symbol.symbolId()) ?? 0],
				helperNames: names,
				helperTypes: [for (name in names) helpers.get(name)?.scalar ?? Void],
				appended: appended,
				derivedSlots: derivedSlots
			});
		}
		return appended;
	}

	/** Whether `cache`, last build's `finishAppended`, is what it appends now, the program's functions indexed by `input`. */
	function cachedFinishHolds(cache:compiler.ir.reuse.IrWarmRecords.IrNullableScalarFlowFinishCache,
			input:Null<compiler.ir.pipeline.IrFunctionIndex>):Bool {
		if (cache.results != results || cache.candidateNames.length != orderedCandidates.length
			|| !IrWalkTables.sameObjectList(cache.objectsIn, program.objects))
			return false;
		for (i in 0...orderedCandidates.length) {
			var fn = orderedCandidates[i], id = fn.symbol.symbolId();
			if (fn.name != cache.candidateNames[i]
				|| (inputs.get(id) ?? 0) != cache.candidateVersions[i]
				|| (shapes.get(id) ?? 0) != cache.candidateShapes[i])
				return false;
		}
		var emitted = 0;
		for (name in helpers.keys())
			if (input == null || !input.exists(name))
				emitted++;
		if (emitted != cache.helperNames.length)
			return false;
		for (i in 0...cache.helperNames.length) {
			var helperName = cache.helperNames[i], helper = helpers.get(helperName);
			if (helper == null || (input != null && input.exists(helperName))
				|| !IrTypeIdentity.same(helper.scalar, cache.helperTypes[i]))
				return false;
		}
		return true;
	}

	/** The helper `name` that `request` asks for. */
	static function helper(name:String, request:NullableScalarHelper):IrFunction {
		var type = request.scalar;
		switch request.role {
			case Make, Payload:
				return fieldHelper(request.role.match(Make), type);
			case Normalize(_, _):
				throw new InternalError('The nullable scalar flow makes no normalizer "$name"');
			case Require, Equal:
		}
		var builder = new IrBuilder(),
			present = builder.argument("present", Bool),
			payload = builder.argument("payload", type);
		if (request.role.match(Equal)) {
			var otherPresent = builder.argument("other-present", Bool),
				otherPayload = builder.argument("other-payload", type),
				same = builder.createBlock(),
				different = builder.createBlock(),
				absent = builder.createBlock(),
				compare = builder.createBlock();
			builder.branch(builder.equal(present, otherPresent), same, different);
			builder.select(different);
			builder.returnValue(builder.constBool(false));
			builder.select(same);
			builder.branch(present, compare, absent);
			builder.select(absent);
			builder.returnValue(builder.constBool(true));
			builder.select(compare);
			builder.returnValue(builder.equal(payload, otherPayload));
			return builder.finish(name, Bool, NullableScalar(type, Equal));
		}
		var yes = builder.createBlock(), no = builder.createBlock();
		builder.branch(present, yes, no);
		builder.select(yes);
		builder.returnValue(payload);
		builder.select(no);
		builder.throwValue(builder.toDyn(builder.constString("Null access")));
		return builder.finish(name, type, NullableScalar(type, Require));
	}

	/** Minimum body size above which a candidate's boxed entry forwards to its split specialization instead of duplicating the body. */
	static inline final FORWARD_ADAPTER_THRESHOLD = 24;

	/** `fn` with its nullable scalars split, or its specialization (`clone`); `fn` itself when nothing changes. */
	static function rewritten(flow:IrBodyNullableScalars, fn:IrFunction, builder:IrBodyBuilder, clone:Bool):IrFunction {
		var body = fn.encodedBody();
		if (!clone && body.instructionCount() > FORWARD_ADAPTER_THRESHOLD) {
			var shape = flow.forwardingShape(fn);
			if (shape != 0)
				return IrFunction.ofOwnedBody(flow.buildForwardingAdapter(body, shape, builder));
		}
		flow.analyze(body, clone);
		if (!clone && !flow.splits())
			return fn;
		var built = flow.build(body, builder, clone);
		return IrFunction.ofOwnedBody(built);
	}

	/**
	 * The specialization of `name`: `SPLIT_PREFIX` and `name` whole, so specializations of different functions never share a
	 * name, as a function and its private scalar ABI version both may have one.
	 */
	public static function specializationName(name:String):String
		return SPLIT_PREFIX + name;

	/** The name of the specialization of candidate `name`. */
	function specializationOf(name:String):String
		return specializationName(name);

	static inline final RESULT_OBJECT_PREFIX = "$nullable-scalar:result:";

	/** The field of a result pair (`resultObjectName`) that holds its flag. */
	public static inline final RESULT_PRESENT = "present";

	/** The field of a result pair that holds its payload. */
	public static inline final RESULT_PAYLOAD = "payload";

	/** The pair a split result of the scalar `scalar` is returned as (`ValuePair`): a value of its flag and its payload. */
	public static function resultObjectName(scalar:IrType):String
		return RESULT_OBJECT_PREFIX + IrTypeIdentity.text(scalar);

	/**
	 * The pairs of every nullable scalar, declared with a program whose results come back as pairs (`ValuePair`). They do not
	 * depend on the program, so every build declares the same objects.
	 */
	@:processWide("immutable declarations every Wasm program shares")
	public static final RESULT_OBJECTS:Array<IrObject> = [
		for (scalar in [I32, I64, F32, F64, Bool])
			{
				name: resultObjectName(scalar),
				isValue: true,
				base: null,
				interfaces: [],
				fields: [{name: RESULT_PRESENT, type: Bool}, {name: RESULT_PAYLOAD, type: scalar}],
				methods: [],
				nullableResult: scalar
			}
	];

	/**
	 * The fields a `Null<S>` field `name` of a class is stored as (ADR 0023): its flag, then its payload, named as an optional
	 * value's slots are (`IrInlineValueLayout.slotName`). The native reflection of HashLink finds them by those names. The
	 * payload keeps the width `type` declares.
	 */
	public static function splitFields(name:String, type:IrType):Array<IrObjectField>
		return [{name: IrInlineValueLayout.fieldSlot(name, true), type: Bool},
			{name: IrInlineValueLayout.fieldSlot(name, false),
			type: switch type {
				case Nullable(payload): payload;
				default: throw new InternalError('A split field "$name" must be nullable');
			}
		}];

	/** The scalar the field `field` of `owner` or of one of its bases holds when it is stored split, or null. */
	public static function splitScalar(objects:IrObjectTable, owner:String, field:String):Null<IrType> {
		var name:Null<String> = owner, payload = IrInlineValueLayout.fieldSlot(field, false);
		while (name != null) {
			var object = objects.get(name);
			if (object == null)
				return null;
			for (declared in object.fields) {
				if (declared.name == field)
					return null;
				if (declared.name == payload)
					return IrTypeTools.valueType(declared.type);
			}
			name = object.base;
		}
		return null;
	}

	/**
	 * The fields of a class as it declares them: a split field once, by its name and nullable type, where its payload is; its flag
	 * dropped. `split` receives the scalar of each split field.
	 */
	public static function declaredFields(fields:Array<IrObjectField>, split:Map<String, IrType>):Array<IrObjectField> {
		if (!fields.any(field -> IrInlineValueLayout.fieldOfSlot(field.name) != ""))
			return fields;
		var payloads:Map<String, IrObjectField> = [];
		for (field in fields)
			payloads.set(field.name, field);
		var result:Array<IrObjectField> = [];
		for (field in fields) {
			var name = IrInlineValueLayout.fieldOfSlot(field.name);
			if (name == "")
				result.push(field);
			else {
				var payload = payloads.get(IrInlineValueLayout.fieldSlot(name, false)),
					flag = payloads.get(IrInlineValueLayout.fieldSlot(name, true));
				if (payload == null || flag == null)
					result.push(field);
				else if (field == payload) {
					split.set(name, IrTypeTools.valueType(payload.type));
					result.push({name: name, type: Nullable(payload.type)});
				}
			}
		}
		return result;
	}

	/** A read of the split field `field` of `object`: its flag and payload, made one value (`MAKE_PREFIX`). */
	public static function readSplit(builder:IrBuilder, object:IrValue, field:String, scalar:IrType):IrValue
		return builder.call(fieldHelperName(true, scalar), [
			builder.fieldGet(object, IrInlineValueLayout.fieldSlot(field, true), Bool),
			builder.fieldGet(object, IrInlineValueLayout.fieldSlot(field, false), scalar)
		], Nullable(scalar));

	/** A store of `value` into the split field `field` of `object`: whether it is null, and its payload (`PAYLOAD_PREFIX`). */
	public static function writeSplit(builder:IrBuilder, object:IrValue, field:String, scalar:IrType,
			value:IrValue):Void {
		var absent = builder.equal(value, builder.constNull(Nullable(scalar)));
		builder.fieldSet(object, IrInlineValueLayout.fieldSlot(field, true),
			builder.equal(absent, builder.constBool(false)));
		builder.fieldSet(object, IrInlineValueLayout.fieldSlot(field, false),
			builder.call(fieldHelperName(false, scalar), [value], scalar));
	}

	/**
	 * The make and payload helpers of each scalar a split field of `objects` holds, by the scalar's name; in a session (`memos`) the
	 * ones last build made (`IrNamedHelpers`).
	 */
	public static function fieldHelpers(objects:Array<IrObject>, ?memos:IrStageMemos):Array<IrFunction> {
		var cache = memos != null ? memos.fieldHelpersCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& compiler.ir.reuse.IrWalkTables.sameObjectList(cache.objectsIn, objects)) {
			for (slot in cache.helperSlots)
				memos.namedHelpers.holdSlot(slot);
			return cache.helpers;
		}
		var scalars:Null<Map<String, IrType>> = null;
		for (object in objects) {
			var hasSlot = false;
			for (field in object.fields)
				if (IrInlineValueLayout.fieldOfSlot(field.name) != "") {
					hasSlot = true;
					break;
				}
			if (!hasSlot)
				continue;
			var split:Map<String, IrType> = [];
			declaredFields(object.fields, split);
			for (scalar in split) {
				if (scalars == null)
					scalars = [];
				scalars.set(IrTypeIdentity.text(scalar), scalar);
			}
		}
		var helpers:Array<IrFunction> = [];
		var helperSlots:Array<Int> = [];
		if (scalars != null) {
			var names = [for (name in scalars.keys()) name];
			std.Comparison.sort(names);
			for (name in names) {
				var scalar = scalars.get(name);
				if (scalar != null)
					for (make in [true, false]) {
						var fn = memos == null ? fieldHelper(make,
							scalar) : memos.namedHelpers.take(fieldHelperName(make, scalar),
							() -> fieldHelper(make, scalar));
						helpers.push(fn);
						if (memos != null)
							helperSlots.push(memos.namedHelpers.slotOf(fn.name));
					}
			}
		}
		if (memos != null && !memos.checks)
			memos.fieldHelpersCache.set({
				objectsIn: objects.copy(),
				helpers: helpers,
				helperSlots: helperSlots
			});
		return helpers;
	}

	/** The make (`MAKE_PREFIX`) or payload (`PAYLOAD_PREFIX`) helper of a split field of the scalar `type`. */
	public static function fieldHelperName(make:Bool, type:IrType):String
		return (make ? MAKE_PREFIX : PAYLOAD_PREFIX) + IrTypeIdentity.text(type);

	/** The helper `fieldHelperName` names, for the scalar `type`. */
	public static function fieldHelper(make:Bool, type:IrType):IrFunction {
		var builder = new IrBuilder(), name = fieldHelperName(make, type), nullable = Nullable(type);
		if (make) {
			var present = builder.argument("present", Bool),
				payload = builder.argument("payload", type),
				yes = builder.createBlock(),
				no = builder.createBlock();
			builder.branch(present, yes, no);
			builder.select(yes);
			builder.returnValue(builder.toDyn(payload, nullable));
			builder.select(no);
			builder.returnValue(builder.constNull(nullable));
			return builder.finish(name, nullable, NullableScalar(type, Make));
		}
		var value = builder.argument("value", nullable),
			absent = builder.createBlock(),
			present = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(nullable)), absent, present);
		builder.select(absent);
		builder.returnValue(switch type {
			case Bool: builder.constBool(false);
			case F32, F64: builder.constFloat(0, type);
			default: builder.constInt(0, type);
		});
		builder.select(present);
		builder.returnValue(builder.safeCast(value, type));
		return builder.finish(name, type, NullableScalar(type, Payload));
	}

	public static function inner(type:IrType):Null<IrType>
		return switch type {
			case Nullable(I32): I32;
			case Nullable(I64): I64;
			case Nullable(F32): F32;
			case Nullable(F64): F64;
			case Nullable(Bool): Bool;
			default: null;
		};

}

/**
 * The analysis and the rewrite of `IrNullableScalarFlow` on one body at a time, its tables by value id kept between bodies.
 * A candidate is a nullable scalar whose every use can read a presence flag and a payload instead: a null constant, a scalar
 * boxed to its nullable type, a read of a split field, the split result of a call, a phi of candidates, and, in a
 * specialization, a split argument.
 */
@:access(compiler.ir.passes.nullability.IrNullableScalarFlow)
class IrBodyNullableScalars {
	static inline final CANDIDATE = 1;
	static inline final NULL = 2;

	final scratch:IrPassScratch;
	final functions:SymbolMap<IrFunction>;
	final shapes:SymbolMap<Int>;
	final checks:Map<String, NullableScalarHelper>;

	/** By scalar and helper, the symbol id of a split field's make or payload helper, or -1 until asked (`fieldHelperId`). */
	final fieldHelperIds:Array<Int> = [for (_ in 0...10) -1];

	/** The pass this runs for, whose `resolveMethod` says what a call runs. */
	final pass:IrNullableScalarFlow;

	/** The reader of the rewrite being made, through which it reads the candidates and asks for helpers; null to only analyze. */
	public var reader:Null<IrFactReader> = null;

	/** By value id: CANDIDATE while it is one, NULL when a null constant defines it. */
	var states:Array<Int>;

	/** The candidates in the order they were found, rejected ones included. */
	var order:Array<Int>;

	/** By candidate value id, its presence flag's id (the payload's is the next); by payload id, the value that replaces it or -1. */
	var parts:Array<Int>;

	var substitutions:Array<Int>;
	var changed = false;

	/** The result area argument of the specialization being made, when it returns its result split. */
	var area = IrValueId.of(-1);

	/** The shape of the specialization being analyzed or made, 0 for a function itself. */
	var own = 0;

	/** Whether the body being rewritten read yet whether there is any candidate (`IrNullableScalarFlow.ANY`). */
	var anyRead = false;

	public function new(scratch:IrPassScratch, functions:SymbolMap<IrFunction>, shapes:SymbolMap<Int>,
			checks:Map<String, NullableScalarHelper>, pass:IrNullableScalarFlow) {
		this.scratch = scratch;
		this.functions = functions;
		this.shapes = shapes;
		this.checks = checks;
		this.pass = pass;
		states = scratch.firstInts;
		order = scratch.pendingIds;
		parts = scratch.secondInts;
		substitutions = scratch.thirdInts;
	}

	inline function isCandidate(value:IrValueId):Bool
		return (states[value] & CANDIDATE) != 0;

	inline function isNull(value:IrValueId):Bool
		return (states[value] & NULL) != 0;

	function reject(value:IrValueId):Void
		if (isCandidate(value)) {
			states[value] &= ~CANDIDATE;
			changed = true;
		}

	function found(value:IrValueId, state:Int):Void {
		states[value] = state;
		order.push(value);
	}

	/**
	 * Finds the candidates of `body` and rejects those with a use that needs the box. For a specialization (`clone`) its split
	 * arguments are candidates too, and returning a value is a use that does not when it returns the result split.
	 */
	public function analyze(body:IrBody, clone:Bool):Void {
		anyRead = false;
		var self = clone ? candidate(body.name) : null;
		own = self != null ? shapeOf(self) : 0;
		IrPassScratch.filledInts(states, body.valueLimit(), 0);
		order.truncate(0);
		for (index in 0...body.argumentCount())
			if (IrNullableScalarFlow.splitsArgument(own, index))
				found(body.argument(index), CANDIDATE);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists()) {
					var type = IrNullableScalarFlow.inner(body.valueType(out));
					if (type != null)
						switch body.opcode(row) {
							case IrOpcode.ConstNull:
								found(out, CANDIDATE | NULL);
							case IrOpcode.ToDyn if (EnumOf.enumEq(body.valueType(body.operand(row, 0)), type)):
								found(out, CANDIDATE);
							case IrOpcode.Call if (isFieldHelperCall(body, row, true)):
								found(out, CANDIDATE);
							case IrOpcode.Phi:
								found(out, CANDIDATE);
							case IrOpcode.Call, IrOpcode.MethodCall if (splitResultCall(body, row) != null):
								found(out, CANDIDATE);
							default:
						}
				}
				row = body.nextRow(row);
			}
		}
		if (order.length == 0)
			return;
		// All uses of a component value must be expressible without reconstructing its box.
		// Remove whole connected phi groups when any boundary escapes or has an unsupported operation.
		changed = true;
		while (changed) {
			changed = false;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					rejectUses(body, row);
					row = body.nextRow(row);
				}
			}
		}
	}

	/**
	 * What the specialization of candidate `body` can split as its candidates stand: of what its shape splits, the arguments
	 * its analysis keeps, and the result when every value it returns is a candidate.
	 */
	public function analyzeShape(body:IrBody):Int {
		analyze(body, true);
		var shape = own & ~1;
		for (index in 0...body.argumentCount())
			if (IrNullableScalarFlow.splitsArgument(shape, index) && !isCandidate(body.argument(index)))
				shape &= ~(2 << index);
		if (IrNullableScalarFlow.splitsResult(own)) {
			var split = true;
			for (block in 0...body.blockCount()) {
				var row = body.lastRow(block);
				if (row >= 0 && body.opcode(row) == IrOpcode.Return && body.operandCount(row) > 0
					&& !isCandidate(body.operand(row, 0)))
					split = false;
			}
			if (split)
				shape |= 1;
		}
		return shape;
	}

	/** Whether the last analysis left a candidate, so the body changes. */
	public function splits():Bool {
		for (value in order)
			if (isCandidate(IrValueId.of(value)))
				return true;
		return false;
	}

	/** The candidate function a call row targets, when it passes as many arguments as that function takes, or null. */
	function calledCandidate(body:IrBody, row:Int):Null<IrFunction> {
		var called = candidateSymbol(body.symbol(row));
		return called != null && called.arguments.length == body.operandCount(row) ? called : null;
	}

	/**
	 * The candidate a method call row runs, when every receiver of its class runs the same function and the call passes
	 * the receiver and as many arguments as that function takes, or null.
	 */
	function methodCandidate(body:IrBody, row:Int):Null<IrFunction> {
		var receiverVal = body.operand(row, 0);
		var receiverType = switch body.valueType(receiverVal) {
			case Obj(nameSym): nameSym;
			default: return null;
		};
		if (!mayCall())
			return null;
		var methodSym = body.symbol(row), current = reader;
		if (current != null)
			current.read(IrNullableScalarFlow.RESOLVE,
				SymbolTable.internPair(receiverType, SymbolId.fromInt(methodSym.id)).name());
		var receiverId = body.valueSymbolId(receiverVal);
		var name = !receiverId.isNone() ? pass.resolveMethodById(receiverId, methodSym)
			: pass.resolveMethod(receiverType.name(), methodSym.name);
		if (name == null)
			return null;
		var called = candidate(name);
		return called != null && called.arguments.length == body.operandCount(row) ? called : null;
	}

	/** The candidate a call or method call row runs, through its specialization when the call passes it what it splits, or null. */
	function calledSpecialization(body:IrBody, row:Int):Null<IrFunction> {
		var called = switch body.opcode(row) {
			case IrOpcode.Call: candidateSymbol(body.symbol(row)) != null ? calledCandidate(body, row) : null;
			case IrOpcode.MethodCall: methodCandidate(body, row);
			default: null;
		};
		return called != null && expands(body, row, called) ? called : null;
	}

	/** The candidate a call row runs whose specialization returns its result split, or null; whether the call reaches it yet or not. */
	function splitResultCall(body:IrBody, row:Int):Null<IrFunction> {
		var called = switch body.opcode(row) {
			case IrOpcode.Call: candidateSymbol(body.symbol(row)) != null ? calledCandidate(body, row) : null;
			case IrOpcode.MethodCall: methodCandidate(body, row);
			default: null;
		};
		return called != null && IrNullableScalarFlow.splitsResult(shapeOf(called)) ? called : null;
	}

	inline function shapeOf(called:IrFunction):Int
		return shapes.get(called.symbol.symbolId()) ?? 0;

	/** The candidate `symbol`, read as a fact while a function is rewritten (lock-free `SymbolId` lookup). */
	function candidateSymbol(symbol:IrSymbol):Null<IrFunction> {
		if (!mayCall())
			return null;
		var current = reader;
		if (current != null)
			current.read(IrNullableScalarFlow.CANDIDATE, symbol.name);
		return functions.get(symbol.symbolId());
	}

	/** The candidate `name`, read as a fact while a function is rewritten. */
	function candidate(name:String):Null<IrFunction> {
		if (!mayCall())
			return null;
		var current = reader;
		if (current != null)
			current.read(IrNullableScalarFlow.CANDIDATE, name);
		var id = SymbolTable.known(name);
		return id.isNone() ? null : functions.get(id);
	}

	/**
	 * Whether a call may run a candidate: while a function is rewritten, whether there is any (`IrNullableScalarFlow.ANY`, read
	 * once per body), so a rewrite reads no call's candidacy while there is none; always while the candidates are chosen.
	 */
	function mayCall():Bool {
		var current = reader;
		if (current == null)
			return true;
		if (!anyRead) {
			anyRead = true;
			current.read(IrNullableScalarFlow.ANY, "");
		}
		return pass.anyCandidate;
	}

	/** Asks for the helper of `kind`, named `name`, for the scalar `type`. */
	function need(kind:Int, name:String, type:IrType):Void {
		var current = reader;
		if (current != null)
			current.request(kind, type);
		else
			checks.set(name, {role: IrNullableScalarFlow.roleOf(kind), scalar: type});
	}

	function isEqualityOfNullables(body:IrBody, row:Int):Bool {
		if (body.symbol(row).name != "__dynamic_equal" || body.operandCount(row) != 2)
			return false;
		var left = body.valueType(body.operand(row, 0));
		return EnumOf.enumEq(left, body.valueType(body.operand(row, 1))) && IrNullableScalarFlow.inner(left) != null;
	}

	function rejectUses(body:IrBody, row:Int):Void {
		var count = body.operandCount(row);
		switch body.opcode(row) {
			case IrOpcode.Phi:
				var out = body.output(row), eligible = isCandidate(out);
				for (index in 0...count)
					if (!isCandidate(body.operand(row, index)))
						eligible = false;
				if (!eligible) {
					reject(out);
					for (index in 0...count)
						reject(body.operand(row, index));
				}
			case IrOpcode.MethodCall if (methodCandidate(body, row) != null):
				rejectCall(body, row, methodCandidate(body, row));
			case IrOpcode.Call if (candidateSymbol(body.symbol(row)) != null):
				rejectCall(body, row, calledCandidate(body, row));
			case IrOpcode.Call if (isEqualityOfNullables(body, row)):
				if (!isCandidate(body.operand(row, 0)) || !isCandidate(body.operand(row, 1))) {
					reject(body.operand(row, 0));
					reject(body.operand(row, 1));
				}
			case IrOpcode.Return if (IrNullableScalarFlow.splitsResult(own)):
			case IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Branch, IrOpcode.Switch:
				if (count > 0)
					reject(body.operand(row, 0));
			case IrOpcode.Unreachable, IrOpcode.Jump:
			case opcode:
				for (index in 0...count) {
					var value = body.operand(row, index);
					if (isCandidate(value) && !allowedUse(body, opcode, row, index, value))
						reject(value);
				}
		}
	}

	/**
	 * A call of candidate `called` (null when the row does not reach one) goes to its specialization when it passes a candidate
	 * for each argument that splits; else to the function itself, which takes every argument boxed and returns its result boxed.
	 */
	function rejectCall(body:IrBody, row:Int, called:Null<IrFunction>):Void {
		var shape = called == null ? 0 : shapeOf(called), out = body.output(row);
		if (called != null && expands(body, row, called)) {
			for (index in 0...body.operandCount(row))
				if (!IrNullableScalarFlow.splitsArgument(shape, index))
					reject(body.operand(row, index));
			return;
		}
		for (index in 0...body.operandCount(row))
			reject(body.operand(row, index));
		if (out.exists())
			reject(out);
	}

	function allowedUse(body:IrBody, opcode:IrOpcode, row:Int, index:Int, value:IrValueId):Bool
		return switch opcode {
			case IrOpcode.SafeCast:
				var inner = IrNullableScalarFlow.inner(body.valueType(value));
				index == 0 && inner != null && EnumOf.enumEq(body.valueType(body.output(row)), inner);
			case IrOpcode.Equal:
				var left = body.operand(row, 0), right = body.operand(row, 1);
				(left == value && isNull(right)) || (right == value && isNull(left));
			case IrOpcode.Call:
				isFieldHelperCall(body, row, false);
			default:
				false;
		};

	/**
	 * Whether `row` calls a split field's make helper (`make`) or payload helper: the one of the scalar it makes or takes
	 * (`IrNullableScalarFlow.fieldHelperName`).
	 */
	function isFieldHelperCall(body:IrBody, row:Int, make:Bool):Bool {
		if (body.opcode(row) != IrOpcode.Call || body.operandCount(row) != (make ? 2 : 1)
			|| (make && !body.output(row).exists()))
			return false;
		var scalar = IrNullableScalarFlow.inner(body.valueType(make ? body.output(row) : body.operand(row, 0)));
		return scalar != null && body.symbol(row).id == fieldHelperId(make, scalar);
	}

	/** The symbol id of the make helper (`make`) or the payload helper of `scalar`, found once each. */
	function fieldHelperId(make:Bool, scalar:IrType):Int {
		var index = (switch scalar {
			case I32: 0;
			case I64: 1;
			case F32: 2;
			case F64: 3;
			default: 4;
		}) * 2 + (make ? 1 : 0);
		var id = fieldHelperIds[index];
		if (id < 0)
			fieldHelperIds[index] = id = IrSymbol.of(IrNullableScalarFlow.fieldHelperName(make, scalar)).id;
		return id;
	}

	/** The scalar that `value`, a candidate, holds when present. */
	static function scalarOf(body:IrBody, value:IrValueId):IrType {
		var scalar = IrNullableScalarFlow.inner(body.valueType(value));
		if (scalar == null)
			throw new InternalError("A nullable scalar candidate holds no scalar");
		return scalar;
	}

	/** The presence flag of candidate `value`, or what replaces it. */
	inline function present(value:IrValueId):IrValueId
		return substituted(parts[value]);

	/** The payload of candidate `value`, or what replaces it. */
	inline function payload(value:IrValueId):IrValueId
		return substituted(parts[value] + 1);

	/** The value `id` stands for: itself, or what replaces it. */
	function substituted(id:Int):IrValueId {
		var replacement = id < substitutions.length ? substitutions[id] : -1;
		return IrValueId.of(replacement >= 0 ? replacement : id);
	}

	/** The split shape of `fn` when `fn` itself is a candidate, recording the candidacy read for warm-rebuild memos. */
	public function forwardingShape(fn:IrFunction):Int {
		anyRead = false;
		var called = candidateSymbol(fn.symbol);
		return called == null ? 0 : shapeOf(called);
	}

	/**
	 * A thin boxed entry for `body` that unpacks its split nullable arguments, calls `body`'s split specialization, and re-boxes
	 * a split result. Used for large candidates whose boxed entry stays live (e.g. vtable/closure) so the body is not duplicated.
	 */
	public function buildForwardingAdapter(body:IrBody, shape:Int, builder:IrBodyBuilder):IrBody {
		var next = body.valueLimit();
		builder.startFrom(body);
		var boolType = body.typeId(Bool),
			where = body.blockCount() > 0 && body.firstRow(0) >= 0 ? body.position(body.firstRow(0))
				: compiler.ir.IrPosition.generated("nullable-scalar-forward"),
			callOperands:Array<IrValueId> = [];
		builder.beginBlock(0);
		for (index in 0...body.argumentCount()) {
			var argument = body.argument(index);
			if (IrNullableScalarFlow.splitsArgument(shape, index)) {
				var argType = body.valueType(argument),
					scalar = scalarOf(body, argument),
					nullValue = IrValueId.of(next++),
					absent = IrValueId.of(next++),
					falseValue = IrValueId.of(next++),
					presentValue = IrValueId.of(next++),
					payloadValue = IrValueId.of(next++),
					payloadHelper = IrNullableScalarFlow.helperName(IrNullableScalarFlow.PAYLOAD, scalar);
				builder.defineValue(nullValue, "$nullable-null", body.typeId(argType));
				builder.defineValue(absent, "$nullable-absent", boolType);
				builder.defineValue(falseValue, "$nullable-false", boolType);
				builder.defineValue(presentValue, "$nullable-present", boolType);
				builder.defineValue(payloadValue, "$nullable-payload", body.typeId(scalar));
				builder.row(IrOpcode.ConstNull, nullValue, 0, where);
				builder.operandId(argument);
				builder.operandId(nullValue);
				builder.row(IrOpcode.Equal, absent, 0, where);
				builder.row(IrOpcode.ConstBool, falseValue, 0, where);
				builder.operandId(absent);
				builder.operandId(falseValue);
				builder.row(IrOpcode.Equal, presentValue, 0, where);
				need(IrNullableScalarFlow.PAYLOAD, payloadHelper, scalar);
				builder.operandId(argument);
				builder.row(IrOpcode.Call, payloadValue, IrSymbol.of(payloadHelper).id, where);
				callOperands.push(presentValue);
				callOperands.push(payloadValue);
			} else
				callOperands.push(argument);
		}
		var splitsRes = IrNullableScalarFlow.splitsResult(shape),
			usesArea = splitsRes && pass.results == ResultArea,
			areaValue = IrValueId.of(-1);
		if (usesArea) {
			var size = IrValueId.of(next++);
			builder.defineValue(size, "$hl:result-size", body.typeId(I32));
			builder.row(IrOpcode.ConstInt, size, IrHlFrameStorage.SLOT_BYTES, where);
			areaValue = IrValueId.of(next++);
			builder.defineValue(areaValue, "$hl:result-area", body.typeId(IrHlFrameStorage.AREA));
			builder.operandId(size);
			builder.row(IrOpcode.Call, areaValue, IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id, where);
			callOperands.push(areaValue);
		}
		var specSymbol = IrSymbol.of(pass.specializationOf(body.name)).id;
		if (!splitsRes) {
			var result = IrValueId.of(next++);
			builder.defineValue(result, "$nullable-forward",
				body.typeId(IrTypeTools.valueType(compiler.ir.IrTypeIds.type(body.result))));
			for (operand in callOperands)
				builder.operandId(operand);
			builder.row(IrOpcode.Call, result, specSymbol, where);
			builder.operandId(result);
			builder.row(IrOpcode.Return, -1, 0, where);
		} else {
			var scalar = IrNullableScalarFlow.inner(compiler.ir.IrTypeIds.type(body.result));
			if (scalar == null)
				throw new InternalError('${body.name} returns a split result of no nullable scalar');
			var flag = IrValueId.of(next++),
				value = IrValueId.of(next++),
				boxed = IrValueId.of(next++),
				makeHelper = IrNullableScalarFlow.helperName(IrNullableScalarFlow.MAKE, scalar);
			builder.defineValue(flag, "$nullable-present", boolType);
			builder.defineValue(value, "$nullable-payload", body.typeId(scalar));
			builder.defineValue(boxed, "$nullable-boxed", body.result);
			if (usesArea) {
				for (operand in callOperands)
					builder.operandId(operand);
				builder.row(IrOpcode.Call, flag, specSymbol, where);
				var offset = IrValueId.of(next++);
				builder.defineValue(offset, "$hl:result-offset", body.typeId(I32));
				builder.row(IrOpcode.ConstInt, offset, 0, where);
				builder.operandId(areaValue);
				builder.operandId(offset);
				builder.row(IrOpcode.Call, value, IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id, where);
			} else {
				var pair = IrValueId.of(next++);
				builder.defineValue(pair, "$nullable-result",
					body.typeId(Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalar)))));
				for (operand in callOperands)
					builder.operandId(operand);
				builder.row(IrOpcode.Call, pair, specSymbol, where);
				builder.operandId(pair);
				builder.row(IrOpcode.FieldGet, flag, IrSymbol.of(IrNullableScalarFlow.RESULT_PRESENT).id, where);
				builder.operandId(pair);
				builder.row(IrOpcode.FieldGet, value, IrSymbol.of(IrNullableScalarFlow.RESULT_PAYLOAD).id, where);
			}
			need(IrNullableScalarFlow.MAKE, makeHelper, scalar);
			builder.operandId(flag);
			builder.operandId(value);
			builder.row(IrOpcode.Call, boxed, IrSymbol.of(makeHelper).id, where);
			builder.operandId(boxed);
			builder.row(IrOpcode.Return, -1, 0, where);
		}
		return builder.finishAs(body.name, body.kind, body.result, false, body.retention, body.nonNullMask);
	}

	/**
	 * The body of the last analysis with its candidates split, made with `builder`: for the function itself, or for its
	 * specialization (`clone`), which takes each nullable argument as a flag and a payload under its own name.
	 */
	public function build(body:IrBody, builder:IrBodyBuilder, clone:Bool):IrBody {
		var next = body.valueLimit();
		builder.startFrom(body);
		var boolType = body.typeId(Bool);
		IrPassScratch.filledInts(parts, body.valueLimit(), -1);
		for (value in order) {
			var id = IrValueId.of(value);
			if (!isCandidate(id))
				continue;
			parts[value] = next;
			builder.defineValue(IrValueId.of(next++), "$nullable-present", boolType);
			builder.defineValue(IrValueId.of(next++), "$nullable-payload",
				body.typeId(scalarOf(body, id)));
		}
		// A boxed scalar's payload is the scalar, a split field's flag and payload are its two reads, and the payload stored
		// into a split field is the candidate's payload: each replaced by what it is.
		IrPassScratch.filledInts(substitutions, next, -1);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists())
					switch body.opcode(row) {
						case IrOpcode.ToDyn if (isCandidate(out)):
							substitutions[parts[out] + 1] = body.operand(row, 0);
						case IrOpcode.Call if (isCandidate(out) && isFieldHelperCall(body, row, true)):
							substitutions[parts[out]] = body.operand(row, 0);
							substitutions[parts[out] + 1] = body.operand(row, 1);
						default:
					}
				row = body.nextRow(row);
			}
		}
		// Once a branch has ruled out null for this SSA value, the checked unbox is just the payload.
		var proven:Null<IrValueMarks> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (storesPayload(body, row))
					substitutions[body.output(row)] = parts[body.operand(row, 0)] + 1;
				else if (body.opcode(row) == IrOpcode.SafeCast && isCandidate(body.operand(row, 0))) {
					if (proven == null)
						proven = IrNonNullFacts.provenCastInputs(body, scratch.bodyGraph.reset(body), scratch.nonNull);
					if (proven.has(row))
						substitutions[body.output(row)] = parts[body.operand(row, 0)] + 1;
				}
				row = body.nextRow(row);
			}
		}
		if (proven != null)
			scratch.nonNull.releaseLargeBuffers();
		// SSA has no cycles, so following each chain to its end leaves every substitution one step long, as `copyRow` applies it.
		for (id in 0...next) {
			var target = substitutions[id];
			while (target >= 0 && substitutions[target] >= 0)
				target = substitutions[target];
			substitutions[id] = target;
		}
		area = IrValueId.of(-1);
		if (clone) {
			builder.clearArguments();
			for (index in 0...body.argumentCount()) {
				var argument = body.argument(index);
				if (IrNullableScalarFlow.splitsArgument(own, index)) {
					if (!isCandidate(argument))
						throw new InternalError('The specialization of ${body.name} splits an argument its analysis keeps boxed');
					builder.addArgument(present(argument));
					builder.addArgument(payload(argument));
				} else
					builder.addArgument(argument);
			}
			if (IrNullableScalarFlow.splitsResult(own) && pass.results == ResultArea) {
				area = IrValueId.of(next++);
				builder.defineValue(area, "$hl:result-area", body.typeId(IrHlFrameStorage.AREA));
				builder.addArgument(area);
			}
		}
		for (block in 0...body.blockCount()) {
			builder.beginBlock(body.blockId(block));
			var row = body.firstRow(block);
			while (row >= 0) {
				next = buildRow(body, builder, row, next, boolType);
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount()) {
			var value = body.bindingValue(index);
			if (!isCandidate(value))
				builder.copyBinding(body, index, substituted(value));
		}
		var areaResult = pass.results == ResultArea && IrNullableScalarFlow.splitsResult(own);
		var kind = clone ? (switch body.kind {
			// The restored call of a scalar closure is itself in the scalar call ABI, as a scalar-arguments copy is; a fresh-arguments
			// specialization is kept out of the ABI as one, and a result-area return also takes the scalar call ABI.
			case ScalarArguments(_, _), FreshArguments(_),
				ScalarClosure(_, RestoredCall): NullableScalarArguments(true);
			default: NullableScalarArguments(areaResult);
		}) : body.kind;
		var nonNullMask = body.nonNullMask;
		if (clone) {
			nonNullMask = body.nonNullMask & IrBody.FUNCTION_MARKS;
			if (!IrNullableScalarFlow.splitsResult(own) && (body.nonNullMask & IrBody.NON_NULL_RETURN) != 0)
				nonNullMask |= IrBody.NON_NULL_RETURN;
			var outIndex = 0;
			for (index in 0...body.argumentCount()) {
				if (IrNullableScalarFlow.splitsArgument(own, index)) {
					outIndex += 2;
				} else {
					if (index < IrBody.MASKED_ARGUMENTS && outIndex < IrBody.MASKED_ARGUMENTS
						&& (body.nonNullMask & (1 << (index + 1))) != 0)
						nonNullMask |= 1 << (outIndex + 1);
					outIndex++;
				}
			}
		}
		return builder.finishAs(clone ? pass.specializationOf(body.name) : body.name, kind,
			IrNullableScalarFlow.splitsResult(own) ? body.typeId(splitResultType(body)) : body.result, body.inlineHint,
			clone ? IrRetention.Reachable : body.retention, nonNullMask);
	}

	/** Appends `row` rewritten, or as it is; the next new value's id after it. */
	function buildRow(body:IrBody, builder:IrBodyBuilder, row:Int, next:Int, boolType:Int):Int {
		var where = body.position(row), out = body.output(row);
		switch body.opcode(row) {
			case IrOpcode.Call, IrOpcode.MethodCall if (calledSpecialization(body, row) != null):
				var called = calledSpecialization(body, row);
				if (called != null)
					next = buildCall(body, builder, row, called, next, boolType);
			case IrOpcode.Return if (IrNullableScalarFlow.splitsResult(own)):
				next = returnResult(body, builder, row, next);
			case IrOpcode.Call if (isEqualityOfNullables(body, row) && isCandidate(body.operand(row, 0))
				&& isCandidate(body.operand(row, 1))):
				var left = body.operand(row, 0),
					right = body.operand(row, 1),
					type = scalarOf(body, left),
					name = IrNullableScalarFlow.helperName(IrNullableScalarFlow.EQUAL, type);
				need(IrNullableScalarFlow.EQUAL, name, type);
				builder.operandId(present(left));
				builder.operandId(payload(left));
				builder.operandId(present(right));
				builder.operandId(payload(right));
				builder.row(IrOpcode.Call, out, IrSymbol.of(name).id, where);
			case IrOpcode.ConstNull if (isCandidate(out)):
				builder.row(IrOpcode.ConstBool, present(out), 0, where);
				var value = payload(out);
				switch IrNullableScalarFlow.inner(body.valueType(out)) {
					case I32, I64:
						builder.row(IrOpcode.ConstInt, value, 0, where);
					case F32, F64:
						builder.row(IrOpcode.ConstFloat, value, builder.float(0), where);
					case Bool:
						builder.row(IrOpcode.ConstBool, value, 0, where);
					case other:
						throw new InternalError('Invalid nullable scalar payload $other');
				}
			case IrOpcode.ToDyn if (isCandidate(out)):
				builder.row(IrOpcode.ConstBool, present(out), 1, where);
			case IrOpcode.Call if (out.exists() && isCandidate(out) && isFieldHelperCall(body, row, true)):
			case IrOpcode.Call if (storesPayload(body, row)):
			case IrOpcode.Phi if (isCandidate(out)):
				var count = body.operandCount(row);
				for (index in 0...count)
					builder.operandId(present(body.operand(row, index)));
				var start = builder.poolStart();
				for (index in 0...count)
					builder.int(body.auxInt(row, index));
				builder.row(IrOpcode.Phi, present(out), start, where);
				for (index in 0...count)
					builder.operandId(payload(body.operand(row, index)));
				start = builder.poolStart();
				for (index in 0...count)
					builder.int(body.auxInt(row, index));
				builder.row(IrOpcode.Phi, payload(out), start, where);
			case IrOpcode.SafeCast if (isCandidate(body.operand(row, 0))):
				if (substitutions[out] >= 0)
					return next;
				var value = body.operand(row, 0),
					type = body.valueType(out),
					name = IrNullableScalarFlow.helperName(IrNullableScalarFlow.REQUIRE, type);
				need(IrNullableScalarFlow.REQUIRE, name, type);
				builder.operandId(present(value));
				builder.operandId(payload(value));
				builder.row(IrOpcode.Call, out, IrSymbol.of(name).id, where);
			case IrOpcode.Equal if (nullComparison(body, row)):
				var left = body.operand(row, 0),
					right = body.operand(row, 1),
					value = isNull(left) && isCandidate(right) ? right : left,
					no = IrValueId.of(next++);
				builder.defineValue(no, "$nullable-false", boolType);
				builder.row(IrOpcode.ConstBool, no, 0, where);
				builder.operandId(present(value));
				builder.operandId(no);
				builder.row(IrOpcode.Equal, out, 0, where);
			default:
				builder.copyRow(body, row, substitutions);
		}
		return next;
	}

	/** Whether a call of candidate `called` passes a candidate for each argument it splits, so it calls the specialization. */
	function expands(body:IrBody, row:Int, called:IrFunction):Bool {
		var shape = shapeOf(called);
		for (index in 0...body.operandCount(row))
			if (IrNullableScalarFlow.splitsArgument(shape, index) && !isCandidate(body.operand(row, index)))
				return false;
		return true;
	}

	/**
	 * Appends the call `row` of candidate `called` as one of its specialization: the arguments it splits passed as their flags
	 * and payloads, and, when it returns the result split, the result read back as the target returns it (`NullableScalarResults`),
	 * a candidate's flag and payload or else made one value (`IrNullableScalarFlow.MAKE_PREFIX`). A method call runs the method
	 * directly, so the receiver is checked as the method call would have checked it. The next new value's id after it.
	 */
	function buildCall(body:IrBody, builder:IrBodyBuilder, row:Int, called:IrFunction, next:Int, boolType:Int):Int {
		var where = body.position(row),
			out = body.output(row),
			shape = shapeOf(called),
			split = IrNullableScalarFlow.splitsResult(shape),
			area = split && pass.results == ResultArea;
		if (body.opcode(row) == IrOpcode.MethodCall) {
			builder.operandId(substituted(body.operand(row, 0)));
			builder.row(IrOpcode.NullCheck, IrValueId.of(-1), 0, where);
		}
		var result = IrValueId.of(-1);
		if (area) {
			var size = IrValueId.of(next++);
			builder.defineValue(size, "$hl:result-size", body.typeId(I32));
			builder.row(IrOpcode.ConstInt, size, IrHlFrameStorage.SLOT_BYTES, where);
			result = IrValueId.of(next++);
			builder.defineValue(result, "$hl:result-area", body.typeId(IrHlFrameStorage.AREA));
			builder.operandId(size);
			builder.row(IrOpcode.Call, result, IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id, where);
		}
		for (index in 0...body.operandCount(row)) {
			var argument = body.operand(row, index);
			if (IrNullableScalarFlow.splitsArgument(shape, index)) {
				builder.operandId(present(argument));
				builder.operandId(payload(argument));
			} else
				builder.operandId(substituted(argument));
		}
		var name = IrSymbol.of(pass.specializationOf(called.name)).id;
		if (!split) {
			builder.row(IrOpcode.Call, out, name, where);
			return next;
		}
		var scalar = IrNullableScalarFlow.inner(called.result);
		if (scalar == null)
			throw new InternalError('${called.name} returns a split result of no nullable scalar');
		if (area) {
			builder.operandId(result);
			if (!out.exists()) {
				var ignored = IrValueId.of(next++);
				builder.defineValue(ignored, "$hl:result-call", boolType);
				builder.row(IrOpcode.Call, ignored, name, where);
				return next;
			}
			var flag:IrValueId, value:IrValueId;
			if (isCandidate(out)) {
				flag = IrValueId.of(parts[out]);
				value = IrValueId.of(parts[out] + 1);
			} else {
				flag = IrValueId.of(next++);
				value = IrValueId.of(next++);
				builder.defineValue(flag, "$nullable-present", boolType);
				builder.defineValue(value, "$nullable-payload", body.typeId(scalar));
			}
			builder.row(IrOpcode.Call, flag, name, where);
			var offset = IrValueId.of(next++);
			builder.defineValue(offset, "$hl:result-offset", body.typeId(I32));
			builder.row(IrOpcode.ConstInt, offset, 0, where);
			builder.operandId(result);
			builder.operandId(offset);
			builder.row(IrOpcode.Call, value, IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id, where);
			if (!isCandidate(out)) {
				var make = IrNullableScalarFlow.helperName(IrNullableScalarFlow.MAKE, scalar);
				need(IrNullableScalarFlow.MAKE, make, scalar);
				builder.operandId(flag);
				builder.operandId(value);
				builder.row(IrOpcode.Call, out, IrSymbol.of(make).id, where);
			}
			return next;
		}
		result = IrValueId.of(next++);
		builder.defineValue(result, "$nullable-result",
			body.typeId(Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalar)))));
		builder.row(IrOpcode.Call, result, name, where);
		if (!out.exists())
			return next;
		var flag:IrValueId, value:IrValueId;
		if (isCandidate(out)) {
			flag = IrValueId.of(parts[out]);
			value = IrValueId.of(parts[out] + 1);
		} else {
			flag = IrValueId.of(next++);
			value = IrValueId.of(next++);
			builder.defineValue(flag, "$nullable-present", boolType);
			builder.defineValue(value, "$nullable-payload", body.typeId(scalar));
		}
		for (slot in 0...2) {
			var field = slot == 0 ? flag : value;
			builder.operandId(result);
			builder.row(IrOpcode.FieldGet, field,
				IrSymbol.of(slot == 0
				? IrNullableScalarFlow.RESULT_PRESENT : IrNullableScalarFlow.RESULT_PAYLOAD).id, where);
		}
		if (!isCandidate(out)) {
			var make = IrNullableScalarFlow.helperName(IrNullableScalarFlow.MAKE, scalar);
			need(IrNullableScalarFlow.MAKE, make, scalar);
			builder.operandId(flag);
			builder.operandId(value);
			builder.row(IrOpcode.Call, out, IrSymbol.of(make).id, where);
		}
		return next;
	}

	/** The type the specialization of `body`, which returns its result split, returns: `Bool` (presence), or the result's pair. */
	function splitResultType(body:IrBody):IrType {
		if (pass.results != ValuePair)
			return Bool;
		var scalar = IrNullableScalarFlow.inner(compiler.ir.IrTypeIds.type(body.result));
		if (scalar == null)
			throw new InternalError('${body.name} returns a split result of no nullable scalar');
		return Obj(SymbolTable.intern(IrNullableScalarFlow.resultObjectName(scalar)));
	}

	/**
	 * Appends the return `row` of the specialization being made, which returns its result split: the payload stored into the
	 * caller's result area with the presence flag returned directly (`ResultArea`), or returned as the result's pair (`ValuePair`).
	 * The next new value's id.
	 */
	function returnResult(body:IrBody, builder:IrBodyBuilder, row:Int, next:Int):Int {
		var where = body.position(row),
			returned = body.operand(row, 0),
			flag = present(returned),
			value = payload(returned),
			fields = [
				IrNullableScalarFlow.RESULT_PRESENT,
				IrNullableScalarFlow.RESULT_PAYLOAD
			];
		if (pass.results == ValuePair) {
			var pair = IrValueId.of(next++);
			builder.defineValue(pair, "$nullable-result", body.typeId(splitResultType(body)));
			builder.row(IrOpcode.ValueInit, pair, 0, where);
			for (slot in 0...2) {
				builder.operandId(pair);
				builder.operandId(slot == 0 ? flag : value);
				builder.row(IrOpcode.FieldSet, -1, IrSymbol.of(fields[slot]).id, where);
			}
			builder.operandId(pair);
			builder.row(IrOpcode.Return, -1, 0, where);
			return next;
		}
		var offset = IrValueId.of(next++), stored = IrValueId.of(next++);
		builder.defineValue(offset, "$hl:result-offset", body.typeId(I32));
		builder.defineValue(stored, "$hl:result-store", body.typeId(Void));
		builder.row(IrOpcode.ConstInt, offset, 0, where);
		builder.operandId(area);
		builder.operandId(offset);
		builder.operandId(value);
		builder.row(IrOpcode.Call, stored, IrSymbol.of(IrHlFrameStorage.AREA_STORE).id, where);
		builder.operandId(flag);
		builder.row(IrOpcode.Return, -1, 0, where);
		return next;
	}

	/** Whether `row` takes the payload of a candidate to store it into a split field, which the candidate's payload replaces. */
	function storesPayload(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.output(row).exists() && body.operandCount(row) == 1
			&& isCandidate(body.operand(row, 0)) && isFieldHelperCall(body, row, false);

	function nullComparison(body:IrBody, row:Int):Bool {
		var left = body.operand(row, 0), right = body.operand(row, 1);
		return (isCandidate(left) && isNull(right)) || (isCandidate(right) && isNull(left));
	}
}

/** What the nullable scalar flow's choice reads of a function (`IrNullableScalarFlow.CHOICE`): all of it when it may be a candidate. */
class IrNullableCandidateRead {
	/** A function that may not be a candidate, of which the choice reads nothing. */
	@:processWide("a shared immutable marker")
	public static final NONE = new IrNullableCandidateRead(null);

	public final candidate:Null<IrFunction>;

	public function new(candidate:Null<IrFunction>)
		this.candidate = candidate;

	public static function same(left:IrNullableCandidateRead, right:IrNullableCandidateRead):Bool
		return left.candidate == right.candidate;

	/** Writes the candidate by its version: the store's own function after a restart (`read`). */
	public static function write(value:IrNullableCandidateRead, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var candidate = value.candidate;
		table.version(candidate == null ? 0 : candidate.version, output);
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrNullableCandidateRead {
		var candidate = table.loadedFunction(input);
		return candidate == null ? NONE : new IrNullableCandidateRead(candidate);
	}
}
