package compiler.ir.analysis;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.passes.cleanup.IrDeadPureValues;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.analysis.IrTypeAwareWalk.IrClassDependencies;
import compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;
import compiler.ir.analysis.IrTypeAwareWalk.IrWalkRoots;
import compiler.ir.reuse.IrLiveness;
import compiler.ir.reuse.IrStepKey.IrWalkKey;

/**
 * The prune of ADR 0003 §13 at the 3a point of `IrProgramAssembler.assemble` (docs/design/REACHABILITY_WALK.md): after the enum providers are
 * synthesized and before every later pass, a plain HashLink build drops the functions nothing reaches from the entry, so the passes
 * run on the reachable program. The walk is `IrTypeAwareWalk` (whole created classes); the backend's own prune after assembly
 * (`IrReachability.withGeneratedRuntimeRoots`) still runs and keeps a mentioned class's methods, so it removes nothing more of what this one kept.
 *
 * A later pass that calls a function this prune removed would produce a program that does not link (the failure of 2026-11-10), so
 * with `--check-reuse` `checkRemoved` runs after the passes and names the pass, the caller and the removed function.
 */
/** What the prune removed, and the natives reached code calls. */
typedef IrPruneResult = {
	final removed:compiler.core.Symbol.SymbolMap<Bool>;

	/** The (class, method) table entries removed, as `class\u0001method`. */
	final removedMethods:Map<String, Bool>;

	final calledNatives:compiler.core.Symbol.SymbolMap<Bool>;

	/** The functions the prune gave a declaration stub in place of their body (`declarationStub`). */
	final stubbed:compiler.core.Symbol.SymbolMap<Bool>;

	/** The statics whose initializer stores the prune removed, since nothing reached reads them (`IrEntryPrune.run`). */
	final uninitialized:Map<String, Bool>;

	/** Removed or stubbed function bodies in program order before pruning (populated when `declaredMethods` holds). */
	final ?unreachedBodies:Array<IrFunction>;
}

/**
 * What the early prune removed, which check mode (`--check-reuse`) watches the passes after it for: a lookup of a removed function, or
 * a method lookup that visits a removed table entry, is a decision made on something that is gone.
 */
class IrPruneWatch {
	final functions:compiler.core.Symbol.SymbolMap<Bool>;
	final methods:Map<String, Bool>;

	public function new(functions:compiler.core.Symbol.SymbolMap<Bool>, methods:Map<String, Bool>) {
		this.functions = functions;
		this.methods = methods;
	}

	public function noteLookup(pass:String, name:String):Void
		if (functions.exists(compiler.core.Symbol.SymbolTable.intern(name)))
			throw new InternalError('early prune: pass "$pass" looked up function "$name", which the prune removed');

	public function noteMethodLookup(className:String, method:String):Void
		if (methods.exists(className + "\u0001" + method))
			throw new InternalError('early prune: a lookup of method "$method" visited class "$className", whose entry the prune removed');
}

class IrEntryPrune {
	/** The walk of the dispatch decisions, a session's walk (`IrTypeAwareWalk.runKept`). */
	@:processWide("a step's declaration, only ever read")
	public static final DISPATCH_WALK = new IrWalkKey<IrWalkResult>("dispatch-walk", IrTypeAwareWalk.resultCodec());

	/**
	 * The stubs of declarations nothing can call (`declarationStub`), each under its declaration's function key: a stub is made of the
	 * declaration's signature, so last build's stands while that is the same.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final STUBS = new compiler.ir.reuse.IrKeptKey<IrFunction>("ir-declaration-stubs",
		(left, right) -> left == right, (stub, table, output) -> output.int(table.numberOf(stub)),
		(table, input) -> table.loadedAt(input.int()));

	/** The walk the prune removes by. */
	@:processWide("a step's declaration, only ever read")
	public static final PRUNE_WALK = new IrWalkKey<IrWalkResult>("entry-prune-walk", IrTypeAwareWalk.resultCodec());

	/** Each function's liveness after the dispatch walk (`IrLiveness`), which the unreached set and the enum dispatch read. */
	@:processWide("a step's declaration, only ever read")
	public static final DISPATCH_LIVENESS = IrLiveness.declaration("dispatch-walk");

	/** Each function's liveness after the walk the prune removes by (`IrLiveness`). */
	@:processWide("a step's declaration, only ever read")
	public static final PRUNE_LIVENESS = IrLiveness.declaration("entry-prune-walk");

	/**
	 * The walk `run` prunes by, without removing anything: what `roots` (and `@:keep`) reach in `program`. In a session the walk is
	 * the session's walk `key`; the result is the caller's to change.
	 */
	public static function walk(program:IrProgram, roots:Array<String>,
			key:IrWalkKey<IrWalkResult>,
			?classDependencies:IrClassDependencies,
			?stageMemos:compiler.ir.reuse.IrStageMemos,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):IrWalkResult {
		var entries = roots.copy();
		for (fn in program.functions)
			if (fn.retention != Reachable)
				entries.push(fn.name);
		var walkRoots:IrWalkRoots = {functions: entries, types: []};
		if (stageMemos == null)
			return IrTypeAwareWalk.run(program, walkRoots, null, false, false, classDependencies);
		return IrTypeAwareWalk.runKept(key, program, walkRoots, false, classDependencies, stageMemos, run);
	}

	/**
	 * Prunes `program` to what `roots` (the entry's function, the static initializers, the exported functions) and `@:keep` reach.
	 * With `declaredMethods`, for a live layout, every method of every class keeps its table entry: one nothing reaches gets a
	 * declaration stub, so the method a later edit reaches takes a body in the slot it has (docs/design/LIVE_PRUNING.md).
	 *
	 * The static initializers among `initializers` lose their stores to statics nothing reached reads, of values only rows that
	 * observe nothing compute (`withoutUnreadStores`): no run can tell, and a static nobody stores to or reads leaves the program
	 * with the classes only its type names. The result names those statics: a running module ran its initializers once, so a
	 * later edit that reads one of them reloads it (`PatchPlanner`, `GlobalInitialized`).
	 */
	public static function run(program:IrProgram, roots:Array<String>, initializers:Array<String>,
			?classDependencies:IrClassDependencies,
			?stageMemos:compiler.ir.reuse.IrStageMemos, declaredMethods:Bool = false,
			?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):IrPruneResult {
		var received = changes == null ? 0 : changes.producer;
		var inPrevious = changes == null ? 0 : changes.previous;
		var inCurrent = changes == null || changes.previousPositions != null ? null : changes.current;
		var inPrefix = changes == null ? 0 : changes.prefix;
		var walkRun = changes == null ? null : changes.outputRun(program.functions.length);
		if (changes != null)
			changes.clear();
		var removedMethods:Map<String, Bool> = [];
		// The type-aware walk alone: a class that is only mentioned, never created, keeps none of its methods. Its reach beyond what the old walk
		// keeps are the provider rows a dynamic site reaches over the created types (the equality helper of a struct that only `__dynamic_equal`
		// uses), which nothing calls by name until a later pass writes the call.
		var walked = walk(program, roots, PRUNE_WALK, classDependencies, stageMemos, walkRun);
		// What the prune reads of the walk per function is each one's liveness; besides it, the statics reached code reads (the
		// initializers' stores) and the natives it calls (the result). A walk that ran again and changed none of them prunes as
		// last build did.
		var liveness = stageMemos == null ? null : stageMemos.liveness(PRUNE_LIVENESS);
		if (liveness != null)
			liveness.publish(program.functions, walked);
		var cache = stageMemos != null ? stageMemos.entryPruneCache.active(stageMemos.checks) : null;
		if (cache != null && stageMemos != null && liveness != null
			&& cache.declaredMethods == declaredMethods
			&& (cache.walked == walked
			|| (compiler.ir.IrDeclarationEquality.sameSymbolSet(cache.walked.readGlobals, walked.readGlobals)
			&& compiler.ir.IrDeclarationEquality.sameSymbolSet(cache.walked.calledNatives,
			walked.calledNatives)))
			&& IrObjectTools.sameNames(cache.roots, roots)
			&& IrObjectTools.sameNames(cache.initializers, initializers)
			&& compiler.ir.reuse.IrWalkTables.sameObjectList(cache.objectsIn, program.objects)) {
			var fns = program.functions,
				prevFns = cache.functionsIn,
				curLen = fns.length,
				prevLen = prevFns.length;
			if (cache.liveness == liveness.changedIn && curLen == prevLen) {
				var dirtyKept:Null<Array<Int>> = null,
					dirtyRemoved:Null<Array<Int>> = null,
					ok = true;
				var fastCandidates = inPrevious != 0 && inPrevious == cache.receivedRun ? inCurrent : null;
				var scanFrom = fastCandidates != null ? inPrefix : 0;
				inline function checkPos(i:Int):Bool {
					var fn = fns[i], prev = prevFns[i];
					var valid = true;
					if (fn != prev) {
						if (fn.name != prev.name || cache.initializerSet.exists(fn.symbol.symbolId())
							|| cache.result.stubbed.exists(fn.symbol.symbolId())) {
							valid = false;
						} else if (cache.keptOutIndex[i] >= 0) {
							if (dirtyKept == null)
								dirtyKept = [];
							dirtyKept.push(i);
						} else if (declaredMethods || !cache.result.removed.exists(fn.symbol.symbolId())) {
							valid = false;
						} else {
							if (dirtyRemoved == null)
								dirtyRemoved = [];
							dirtyRemoved.push(i);
						}
					}
					return valid;
				}
				if (fastCandidates != null)
					for (i in fastCandidates) {
						if (i >= scanFrom)
							break;
						if (!checkPos(i)) {
							ok = false;
							break;
						}
					}
				if (ok)
					for (i in scanFrom...curLen)
						if (!checkPos(i)) {
							ok = false;
							break;
						}
				if (ok) {
					stageMemos.entryPruneCache.changeInPlace();
					cache.walked = walked;
					var db = stageMemos.database;
					if (cache.stubSlots.length > 0) {
						var stubsKind = STUBS.of(stageMemos);
						for (slot in cache.stubSlots)
							stubsKind.hold(db, slot);
					}
					if (cache.initDerivedSlots.length > 0) {
						var derivedKind = stageMemos.sharedStage("ir-derived", true).functions;
						for (slot in cache.initDerivedSlots)
							derivedKind.hold(db, slot);
					}
					if (initializers.length > 0)
						stageMemos.stageFacts.markStageLive(db, STAGE + ":helpers");
					if (dirtyRemoved != null)
						for (i in dirtyRemoved)
							prevFns[i] = fns[i];
					var outDirty:Array<Int> = [];
					if (dirtyKept != null)
						for (i in dirtyKept) {
							var fn = fns[i], outPos = cache.keptOutIndex[i];
							prevFns[i] = fn;
							cache.functionsOut[outPos] = fn;
							outDirty.push(outPos);
						}
					var out = changes != null ? cache.functionsOut : cache.functionsOut.copy();
					if (changes != null)
						stageMemos.borrowedBaseline = out;
					var runNumber = stageMemos.nextRun(), prevSent = cache.sentRun;
					cache.receivedRun = received;
					cache.sentRun = runNumber;
					if (changes != null)
						changes.produced(runNumber, prevSent, prevSent != 0 ? outDirty : null, out.length);
					program.functions = out;
					program.objects = cache.objectsOut;
					return cache.result;
				}
			} else if (!declaredMethods && cache.walked == walked
				&& (curLen == prevLen + 1 || prevLen == curLen + 1)) {
				var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
				while (prefixLen < minLen
					&& fns[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& fns[curLen - 1 - suffixLen].symbol.functionKey() == prevFns[prevLen - 1 - suffixLen]
					.symbol.functionKey())
					suffixLen++;
				var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
				var canSplice = false;
				if (midCur == 1 && midPrev == 0) {
					var added = fns[prefixLen], addId = added.symbol.symbolId();
					if (!walked.reached.exists(addId) && !walked.declarationOnly.exists(addId)
						&& !cache.initializerSet.exists(addId) && !cache.result.stubbed.exists(addId))
						canSplice = true;
				} else if (midCur == 0 && midPrev == 1) {
					var removedFn = prevFns[prefixLen], remId = removedFn.symbol.symbolId();
					if (cache.keptOutIndex[prefixLen] < 0 && !cache.initializerSet.exists(remId)
						&& !cache.result.stubbed.exists(remId) && cache.result.removed.exists(remId))
						canSplice = true;
				}
				if (canSplice) {
					var ok = true, shift = prevLen - curLen;
					inline function validSurviving(i:Int, old:Int):Bool {
						var fn = fns[i], prev = prevFns[old];
						if (fn == prev)
							return true;
						var symId = fn.symbol.symbolId();
						if (fn.name != prev.name || cache.initializerSet.exists(symId)
							|| cache.result.stubbed.exists(symId))
							return false;
						return cache.keptOutIndex[old] >= 0 || cache.result.removed.exists(symId);
					}
					for (i in 0...prefixLen)
						if (!validSurviving(i, i)) {
							ok = false;
							break;
						}
					if (ok)
						for (i in (curLen - suffixLen)...curLen)
							if (!validSurviving(i, i + shift)) {
								ok = false;
								break;
							}
					if (ok) {
						stageMemos.entryPruneCache.changeInPlace();
						if (midCur == 1) {
							var added = fns[prefixLen];
							prevFns.insert(prefixLen, added);
							cache.keptOutIndex.insert(prefixLen, -1);
							cache.result.removed.set(added.symbol.symbolId(), true);
						} else {
							var removedFn = prevFns[prefixLen];
							prevFns.splice(prefixLen, 1);
							cache.keptOutIndex.splice(prefixLen, 1);
							cache.result.removed.remove(removedFn.symbol.symbolId());
						}
						cache.walked = walked;
						cache.liveness = liveness.changedIn;
						var db = stageMemos.database;
						if (cache.stubSlots.length > 0) {
							var stubsKind = STUBS.of(stageMemos);
							for (slot in cache.stubSlots)
								stubsKind.hold(db, slot);
						}
						if (cache.initDerivedSlots.length > 0) {
							var derivedKind = stageMemos.sharedStage("ir-derived", true).functions;
							for (slot in cache.initDerivedSlots)
								derivedKind.hold(db, slot);
						}
						if (initializers.length > 0)
							stageMemos.stageFacts.markStageLive(db, STAGE + ":helpers");
						var outDirty:Array<Int> = [];
						for (i in 0...curLen) {
							var fn = fns[i];
							if (prevFns[i] != fn) {
								prevFns[i] = fn;
								var outPos = cache.keptOutIndex[i];
								if (outPos >= 0) {
									cache.functionsOut[outPos] = fn;
									outDirty.push(outPos);
								}
							}
						}
						var out = changes != null ? cache.functionsOut : cache.functionsOut.copy();
						if (changes != null)
							stageMemos.borrowedBaseline = out;
						var runNumber = stageMemos.nextRun(), prevSent = cache.sentRun;
						cache.receivedRun = received;
						cache.sentRun = runNumber;
						if (changes != null)
							changes.produced(runNumber, prevSent, prevSent != 0 ? outDirty : null, out.length);
						program.functions = out;
						program.objects = cache.objectsOut;
						return cache.result;
					}
				}
			}
		}
		var cacheInputFns = stageMemos != null && !stageMemos.checks
			? compiler.ir.pipeline.IrFunctionStages.copyWithHeadroom(program.functions) : null;
		var cacheInputObjs = stageMemos != null && !stageMemos.checks ? program.objects.copy() : null;
		var beforeBodies = declaredMethods ? (cacheInputFns ?? program.functions.copy()) : null;
		var reachable = walked.reached;
		// A method named by a reachable call on a class that cannot have an instance keeps its class-table entry and loses its body: the
		// verifier resolves the call against the table, but nothing can receive it, so the body is a stub that throws (the way an interface
		// method without an implementation is). A body that calls natives or other functions no longer keeps them.
		var declared:Map<String, Bool> = [];
		if (declaredMethods)
			for (object in program.objects)
				for (method in object.methods)
					declared.set(method.functionName.name, true);
		var stubbed:compiler.core.Symbol.SymbolMap<Bool> = new compiler.core.Symbol.SymbolMap<Bool>(),
			hasStubs = false,
			stubSlots:Array<Int> = [];
		var stubsKind = stageMemos != null && !stageMemos.checks ? STUBS.of(stageMemos) : null;
		for (index in 0...program.functions.length) {
			var fn = program.functions[index];
			if ((walked.declarationOnly.exists(fn.symbol.symbolId()) || declared.exists(fn.name))
				&& !reachable.exists(fn.symbol.symbolId())) {
				program.functions[index] = declarationStub(fn, stageMemos);
				if (stubsKind != null) {
					var s = stubsKind.slotOf(compiler.ir.IrSymbol.of(fn.name).functionKey());
					if (s >= 0)
						stubSlots.push(s);
				}
				stubbed.set(fn.symbol.symbolId(), true);
				hasStubs = true;
			}
		}
		inline function kept(fn:IrFunction):Bool
			return reachable.exists(fn.symbol.symbolId()) || (hasStubs && stubbed.exists(fn.symbol.symbolId()));
		var removed:compiler.core.Symbol.SymbolMap<Bool> = new compiler.core.Symbol.SymbolMap<Bool>();
		for (fn in program.functions)
			if (!kept(fn))
				removed.set(fn.symbol.symbolId(), true);
		// Only methods whose function was present and pruned belong in `removedMethods`: demand typing leaves an unconstructed
		// library class's methods untyped (never in `program.functions`), so `IrReachability.prune` merely drops their dangling
		// table entries as `IrProgramAssembler.generate` does for unpruned programs.
		for (object in program.objects)
			for (method in object.methods)
				if (removed.exists(method.functionName.symbolId()))
					removedMethods.set(object.name + "\u0001" + method.name, true);
		IrReachability.pruneBySymbol(program, reachable, hasStubs ? stubbed : null);
		if (cache != null && stageMemos != null && cacheInputObjs != null)
			keepPrunedObjects(program.objects, cacheInputObjs, cache);
		var uninitialized:Map<String, Bool> = [],
			initDerivedNames:Array<String> = [],
			named = new SymbolMap<Bool>();
		if (initializers.length > 0) {
			for (name in initializers)
				named.set(SymbolTable.intern(name), true);
			var scratch:Null<IrPassScratch> = null,
				trims = stageMemos == null ? null : new compiler.ir.pipeline.IrDerivedHelpers(STAGE, stageMemos),
				readGlobals = walked.readGlobals,
				emptied = new SymbolMap<Bool>();
			if (trims != null)
				trims.print = (aspect, name) -> {
					var id = SymbolTable.intern(name);
					aspect == STORED_GLOBAL
						? (readGlobals.exists(id) ? "read" : "") : (emptied.exists(id) ? "emptied" : "");
				};
			for (index in 0...program.functions.length) {
				var fn = program.functions[index];
				if (!named.exists(fn.symbol.symbolId()))
					continue;
				if (scratch == null)
					scratch = new IrPassScratch();
				var trimmed = withoutUnreadStores(fn, readGlobals, scratch, uninitialized, trims, stageMemos);
				if (trimmed != null) {
					if (trims != null)
						initDerivedNames.push(fn.name);
					program.functions[index] = trimmed;
					if (initializerSummary(trimmed, scratch, stageMemos).empty)
						emptied.set(trimmed.symbol.symbolId(), true);
				}
			}
			// An initializer left with nothing to do is not called, so it leaves the program with its source positions.
			if (scratch != null && !emptied.isEmpty()) {
				for (index in 0...program.functions.length) {
					var fn = program.functions[index];
					if (named.exists(fn.symbol.symbolId()) && !emptied.exists(fn.symbol.symbolId())) {
						var trimmed = withoutCalls(fn, emptied, scratch, trims, stageMemos);
						if (trimmed != null) {
							if (trims != null)
								initDerivedNames.push(fn.name + "$calls");
							program.functions[index] = trimmed;
						}
					}
				}
				program.functions = [for (fn in program.functions) if (!emptied.exists(fn.symbol.symbolId())) fn];
				for (id in emptied.keys())
					removed.set(id, true);
			}
		}
		var unreachedBodies = beforeBodies == null ? null : [
			for (fn in beforeBodies)
				if (removed.exists(fn.symbol.symbolId()) || stubbed.exists(fn.symbol.symbolId())) fn
		];
		var result:IrPruneResult = {
			removed: removed,
			removedMethods: removedMethods,
			calledNatives: walked.calledNatives,
			stubbed: stubbed,
			uninitialized: uninitialized,
			unreachedBodies: unreachedBodies
		};
		if (cacheInputFns != null && cacheInputObjs != null && stageMemos != null && !stageMemos.checks) {
			var keptOutIndex:Array<Int> = [], outFns = program.functions, outLen = outFns.length, outPos = 0;
			keptOutIndex.resize(cacheInputFns.length);
			for (i in 0...cacheInputFns.length) {
				var inFn = cacheInputFns[i];
				if (outPos < outLen && outFns[outPos] == inFn)
					keptOutIndex[i] = outPos++;
				else {
					if (outPos < outLen && outFns[outPos].name == inFn.name)
						outPos++;
					keptOutIndex[i] = -1;
				}
			}
			var initDerivedSlots:Array<Int> = [];
			if (initDerivedNames.length > 0) {
				var derivedQueries = stageMemos.sharedStage("ir-derived", true),
					derivedKind = derivedQueries.functions;
				for (name in initDerivedNames) {
					var slot = derivedKind.slotOf(derivedQueries.sharedKey(STAGE,
						compiler.ir.IrSymbol.of(name).functionKey()));
					if (slot >= 0)
						initDerivedSlots.push(slot);
				}
			}
			var prevSentRun = cache == null ? 0 : cache.sentRun;
			var prevOutFns = cache == null ? null : cache.functionsOut;
			var runNumber = stageMemos.nextRun();
			stageMemos.entryPruneCache.set({
				receivedRun: received,
				sentRun: runNumber,
				declaredMethods: declaredMethods,
				walked: walked,
				liveness: liveness == null ? 0 : liveness.changedIn,
				roots: roots.copy(),
				initializers: initializers.copy(),
				initializerSet: named,
				objectsIn: cacheInputObjs,
				functionsIn: cacheInputFns,
				keptOutIndex: keptOutIndex,
				functionsOut: outFns.copy(),
				objectsOut: program.objects,
				stubSlots: stubSlots,
				initDerivedSlots: initDerivedSlots,
				result: result
			});
			if (changes != null) {
				if (prevSentRun != 0 && prevOutFns != null)
					changes.diffOutputs(runNumber, prevSentRun, prevOutFns, outFns, outFns.length);
				else
					changes.produced(runNumber, 0, null, outFns.length);
			}
		}
		return result;
	}

	/**
	 * After a prune that ran again, each class whose input is last build's and keeps the same method entries as then is last build's
	 * pruned class, so a later stage that compares classes finds the object it saw: only the classes a method of which became live or
	 * dead are new. `pruned` is changed in place; it and `input` are in the same order, as the prune keeps every class.
	 */
	static function keepPrunedObjects(pruned:Array<IrObject>, input:Array<IrObject>,
			cache:compiler.ir.reuse.IrWarmRecords.IrEntryPruneCache):Void {
		var keptIn = cache.objectsIn, keptOut = cache.objectsOut;
		if (keptIn.length != input.length || keptOut.length != keptIn.length || pruned.length != input.length)
			return;
		for (index in 0...pruned.length) {
			var object = pruned[index], before = keptOut[index];
			if (object == before || object == input[index] || keptIn[index] != input[index]
				|| object.methods.length != before.methods.length)
				continue;
			var same = true;
			for (method in 0...object.methods.length)
				if (object.methods[method] != before.methods[method]) {
					same = false;
					break;
				}
			if (same)
				pruned[index] = before;
		}
	}

	/**
	 * `fn` without its stores to statics `read` does not name whose value only rows that observe nothing compute
	 * (`IrDeadPureValues.unobservableRow`), and without those rows once nothing else uses them; null when it has no such store.
	 * The statics whose stores it removed join `removed`, but for a store of the zero value every global starts with: without it
	 * the static holds what its initializer gives. With `trims`, a session's, the rewrite is last build's when `fn` is the same
	 * and each static it stores is read as it was then.
	 */
	static function initializerSummary(fn:IrFunction, scratch:IrPassScratch,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrInitializerSummary
		return stageMemos == null || fn.version == 0 ? IrInitializerSummary.scan(fn, scratch)
			: INITIALIZER_SUMMARY.of(stageMemos).made(fn, f -> IrInitializerSummary.scan(f, scratch));

	static function withoutUnreadStores(fn:IrFunction, read:compiler.core.Symbol.SymbolMap<Bool>, scratch:IrPassScratch,
			removed:Map<String, Bool>, trims:Null<compiler.ir.pipeline.IrDerivedHelpers>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):Null<IrFunction> {
		var info = initializerSummary(fn, scratch, stageMemos), any = false;
		for (i in 0...info.pureStores.length) {
			var global = info.pureStores[i];
			if (!read.exists(global.symbolId())) {
				any = true;
				if (!info.zeroFlags[i])
					removed.set(global.name, true);
			}
		}
		if (!any)
			return null;
		if (trims == null)
			return trimmed(fn.encodedBody(), read, scratch);
		return trims.make(fn.name, reader -> {
			for (global in info.allGlobals)
				reader.read(STORED_GLOBAL, global.name);
			return trimmed(fn.encodedBody(), read, scratch);
		}, fn.version);
	}

	/** The fact a trimmed initializer reads, by static: whether the walk reached a read of it. */
	static inline final STORED_GLOBAL = 0;

	/** The fact a call-trimmed initializer reads, by callee: whether that callee was emptied. */
	static inline final EMPTIED_CALLEE = 1;

	@:processWide("a contribution's declaration, only ever read")
	public static final INITIALIZER_SUMMARY =
		new compiler.ir.reuse.IrContributionKey<IrInitializerSummary>("entry-prune-initializer",
		IrInitializerSummary.same,
		IrInitializerSummary.write, IrInitializerSummary.readStored);

	/** The stage the trimmed initializers are derived in (`IrDerivedHelpers`). */
	static inline final STAGE = "entry-prune";

	static function trimmed(body:IrBody, read:compiler.core.Symbol.SymbolMap<Bool>, scratch:IrPassScratch):IrFunction {
		// A copy: the function may be a cache's, and a copy's rows are its own to remove.
		var edited = IrBodyEdit.acquireBody(body, scratch.bodyBuilder, false, true);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				var next = edited.nextRow(row);
				if (unreadStore(edited, row, read, scratch))
					edited.removeRow(block, row);
				row = next;
			}
		}
		IrDeadPureValues.runBody(edited, scratch, true);
		return IrFunction.ofOwnedBody(edited);
	}

	/** Whether the store at `row` stores `null`, `0`, `0.0` or `false`, which a global holds before anything stores to it. */
	static function storesZero(body:IrBody, row:Int):Bool {
		var definition = body.definingRow(body.operand(row, 0));
		if (definition < 0)
			return false;
		return switch body.opcode(definition) {
			case IrOpcode.ConstNull: true;
			case IrOpcode.ConstInt, IrOpcode.ConstBool: body.aux(definition) == 0;
			case IrOpcode.ConstFloat:
				var value = body.float(definition);
				value == 0 && 1 / value > 0;
			default: false;
		};
	}

	static function unreadStore(body:IrBody, row:Int, read:compiler.core.Symbol.SymbolMap<Bool>,
			scratch:IrPassScratch):Bool
		return body.opcode(row) == IrOpcode.GlobalSet && !read.exists(body.symbol(row).symbolId())
			&& pure(body, body.operand(row, 0), scratch);

	/** Whether a body of one block returns without doing anything: every row but its return is unobservable (`IrDeadPureValues.unobservableRow`). */
	static function doesNothing(body:IrBody):Bool {
		if (body.blockCount() != 1)
			return false;
		var terminator = body.terminatorRow(0), row = body.firstRow(0);
		if (terminator < 0 || body.opcode(terminator) != IrOpcode.Return)
			return false;
		while (row >= 0) {
			if (row != terminator && !IrDeadPureValues.unobservableRow(body, row))
				return false;
			row = body.nextRow(row);
		}
		return true;
	}

	/** `fn` without its calls of `targets` whose result nothing uses; null when it has none. */
	static function withoutCalls(fn:IrFunction, targets:SymbolMap<Bool>, scratch:IrPassScratch,
			trims:Null<compiler.ir.pipeline.IrDerivedHelpers>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):Null<IrFunction> {
		var info = initializerSummary(fn, scratch, stageMemos), hits = false;
		for (callee in info.calls)
			if (targets.exists(callee.symbolId())) {
				hits = true;
				break;
			}
		if (!hits)
			return null;
		function make():IrFunction {
			var body = fn.encodedBody(),
				edited = IrBodyEdit.acquireBody(body, scratch.bodyBuilder, false, true),
				used = scratch.marked;
			used.clear();
			for (block in 0...edited.blockCount()) {
				var row = edited.firstRow(block);
				while (row >= 0) {
					for (index in 0...edited.operandCount(row))
						used.add(edited.operand(row, index));
					row = edited.nextRow(row);
				}
			}
			for (index in 0...edited.bindingCount())
				used.add(edited.bindingValue(index));
			for (block in 0...edited.blockCount()) {
				var row = edited.firstRow(block);
				while (row >= 0) {
					var next = edited.nextRow(row), output = edited.output(row);
					if (edited.opcode(row) == IrOpcode.Call && targets.exists(edited.symbol(row).symbolId())
						&& !(output.exists() && used.has(output)))
						edited.removeRow(block, row);
					row = next;
				}
			}
			return IrFunction.ofOwnedBody(edited);
		}
		if (trims == null)
			return make();
		return trims.make(fn.name + "$calls", reader -> {
			for (callee in info.calls)
				reader.read(EMPTIED_CALLEE, callee.name);
			return make();
		}, fn.version);
	}

	/** Whether only rows that observe nothing, call or throw compute `value`, arguments aside. */
	static function pure(body:IrBody, value:IrValueId, scratch:IrPassScratch):Bool {
		var seen = scratch.marked, pending = scratch.pendingIds;
		seen.clear();
		pending.truncate(0);
		seen.add(value);
		pending.push(value);
		while (pending.length > 0) {
			var next = IrValueId.of(pending[pending.length - 1]);
			pending.resize(pending.length - 1);
			var row = body.definingRow(next);
			if (row < 0)
				continue;
			if (!IrDeadPureValues.unobservableRow(body, row))
				return false;
			for (index in 0...body.operandCount(row)) {
				var operand = body.operand(row, index);
				if (seen.add(operand))
					pending.push(operand);
			}
		}
		return true;
	}

	/**
	 * The function with the same name and signature and a body that throws: the declaration of a method nothing can call. In a
	 * session it is last build's (`STUBS`) while the signature is the same; with `--check-reuse` a kept stub is made again and
	 * compared.
	 */
	static function declarationStub(fn:IrFunction, stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrFunction {
		function make():IrFunction {
			var builder = new IrBuilder();
			for (argument in fn.arguments)
				builder.argument(argument.name, argument.type);
			builder.unreachable();
			return builder.finish(fn.name, fn.result, fn.kind);
		}
		if (stageMemos == null)
			return make();
		var stubs = STUBS.of(stageMemos),
			key = compiler.ir.IrSymbol.of(fn.name).functionKey(),
			kept = stubs.kept(key);
		if (kept != null && sameDeclaration(kept, fn)) {
			if (stageMemos.checks && !compiler.ir.codec.IrFunctionStateEquality.same(kept, make()))
				throw new compiler.core.InternalError('--check-reuse: the stub of ${fn.name} kept from the last build differs from making it now');
		} else {
			kept = make();
			kept.freeze();
		}
		return stubs.put(stageMemos.database, key, kept);
	}

	static function sameDeclaration(stub:IrFunction, fn:IrFunction):Bool {
		if (!compiler.ir.codec.IrFunctionStateEquality.sameKind(stub.kind, fn.kind)
			|| stub.arguments.length != fn.arguments.length
			|| compiler.ir.IrTypeIdentity.text(stub.result) != compiler.ir.IrTypeIdentity.text(fn.result))
			return false;
		for (index in 0...fn.arguments.length) {
			var a = stub.arguments[index], b = fn.arguments[index];
			if (a.name != b.name
				|| compiler.ir.IrTypeIdentity.text(a.type) != compiler.ir.IrTypeIdentity.text(b.type))
				return false;
		}
		return true;
	}

	/**
	 * The watch of the pipeline run on this thread, between the prune and the end of the stage list (`watching`): thread-scoped, so a
	 * compile only ever sees its own, and cleared when the list ends, also when a pass throws.
	 */
	@:threadScoped("the check-mode watch of the pipeline run on this thread, cleared when its stage list ends")
	static final current = new std.thread.ThreadLocal<Null<IrPruneWatch>>();

	/** Watches the passes on this thread for lookups of what the prune removed, until `watching(null)`. */
	public static function watching(watch:Null<IrPruneWatch>):Void
		current.value = watch;

	/** A method-table lookup of `method` is visiting `className`: in check mode it must not be an entry the prune removed. */
	public static function noteMethodLookup(className:String, method:String):Void {
		var watch = current.value;
		if (watch != null)
			watch.noteMethodLookup(className, method);
	}

	public static function noteLookup(pass:String, name:String):Void {
		var watch = current.value;
		if (watch != null)
			watch.noteLookup(pass, name);
	}

	/** After `pass`: no function calls or closes over a function that `run` removed and no pass created again. */
	public static function checkRemoved(pass:String, functions:Array<IrFunction>,
			removed:compiler.core.Symbol.SymbolMap<Bool>):Void {
		var present = new compiler.core.Symbol.SymbolMap<Bool>();
		for (fn in functions)
			present.set(fn.symbol.symbolId(), true);
		function require(caller:String, callee:compiler.ir.IrSymbol):Void {
			var id = callee.symbolId();
			if (removed.exists(id) && !present.exists(id))
				throw new InternalError('early prune: after "$pass", "$caller" calls "${callee.name}", which the prune removed');
		}
		for (fn in functions) {
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.Call, IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
							require(fn.name, body.symbol(row));
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
	}

	/** Pure `GlobalSet` stores, all `GlobalSet` targets, call targets, and emptiness of one initializer body. */
	public static function scanInitializer(fn:IrFunction, scratch:IrPassScratch):IrInitializerSummary {
		var body = fn.encodedBody(),
			pureStores:Array<IrSymbol> = [],
			zeroFlags:Array<Bool> = [],
			allGlobals:Array<IrSymbol> = [],
			calls:Array<IrSymbol> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.GlobalSet:
						var global = body.symbol(row);
						allGlobals.push(global);
						if (pure(body, body.operand(row, 0), scratch)) {
							pureStores.push(global);
							zeroFlags.push(storesZero(body, row));
						}
					case IrOpcode.Call:
						calls.push(body.symbol(row));
					default:
				}
				row = body.nextRow(row);
			}
		}
		return new IrInitializerSummary(pureStores, zeroFlags, allGlobals, calls, doesNothing(body));
	}
}

/**
 * Persisted summary of a static initializer body for `IrEntryPrune` (ADR 0025, C1): lets `withoutUnreadStores`, `doesNothing`,
 * and `withoutCalls` run without decoding stored initializer bodies on restart.
 */
class IrInitializerSummary {
	public final pureStores:Array<IrSymbol>;
	public final zeroFlags:Array<Bool>;
	public final allGlobals:Array<IrSymbol>;
	public final calls:Array<IrSymbol>;
	public final empty:Bool;

	public function new(pureStores:Array<IrSymbol>, zeroFlags:Array<Bool>, allGlobals:Array<IrSymbol>,
			calls:Array<IrSymbol>, empty:Bool) {
		this.pureStores = pureStores;
		this.zeroFlags = zeroFlags;
		this.allGlobals = allGlobals;
		this.calls = calls;
		this.empty = empty;
	}

	public static function scan(fn:IrFunction, scratch:IrPassScratch):IrInitializerSummary
		return IrEntryPrune.scanInitializer(fn, scratch);

	public static function same(left:IrInitializerSummary, right:IrInitializerSummary):Bool {
		if (left.empty != right.empty || left.pureStores.length != right.pureStores.length
			|| left.allGlobals.length != right.allGlobals.length || left.calls.length != right.calls.length)
			return false;
		for (i in 0...left.pureStores.length)
			if (left.pureStores[i] != right.pureStores[i] || left.zeroFlags[i] != right.zeroFlags[i])
				return false;
		for (i in 0...left.allGlobals.length)
			if (left.allGlobals[i] != right.allGlobals[i])
				return false;
		for (i in 0...left.calls.length)
			if (left.calls[i] != right.calls[i])
				return false;
		return true;
	}

	public static function write(summary:IrInitializerSummary, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.flag(summary.empty);
		output.count(summary.pureStores.length);
		for (i in 0...summary.pureStores.length) {
			output.text(summary.pureStores[i].name);
			output.flag(summary.zeroFlags[i]);
		}
		output.count(summary.allGlobals.length);
		for (global in summary.allGlobals)
			output.text(global.name);
		output.count(summary.calls.length);
		for (callee in summary.calls)
			output.text(callee.name);
	}

	public static function readStored(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrInitializerSummary {
		var empty = input.flag(),
			pureCount = input.count(),
			pureStores:Array<IrSymbol> = [],
			zeroFlags:Array<Bool> = [];
		for (_ in 0...pureCount) {
			pureStores.push(IrSymbol.of(input.text()));
			zeroFlags.push(input.flag());
		}
		var allGlobals = [for (_ in 0...input.count()) IrSymbol.of(input.text())],
			calls = [for (_ in 0...input.count()) IrSymbol.of(input.text())];
		return new IrInitializerSummary(pureStores, zeroFlags, allGlobals, calls, empty);
	}
}
