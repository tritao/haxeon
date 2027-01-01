package compiler.ir.pipeline;

import compiler.core.StdlibNames;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrInstructions;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.reuse.IrWalkTables;
import compiler.runtime.RuntimeType;
import compiler.types.Type.CompilerType;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtKind;
import runtime.NumberText;

/**
 * Selects the runtime surface required by an assembled IR program: lowers C native calls,
 * materializes concrete enums, declares required runtime natives (core, array, string), and
 * synthesizes the `__entry` function.
 */
class IrRuntimeSurface {
	/**
	 * Whole-program runtime surface summary (flags, string fast paths and C-native-calling functions),
	 * memoized across builds by `IrRuntimeNeeds` so unchanged functions are not decoded from the query store.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final NEEDS_STEP = compiler.ir.reuse.IrStepKey.withValues("runtime-surface-needs",
		IrRuntimeNeeds.same, IrProgramAssembler.RUNTIME_NEEDS,
		new compiler.ir.reuse.IrResultCodec<IrRuntimeSurfaceSummary>((summary, _, output) -> {
			output.int(summary.flags);
			output.count(summary.fastPaths.length);
			for (name in summary.fastPaths)
				output.text(name);
			output.count(summary.cNativeFunctions.length);
			for (name in summary.cNativeFunctions)
				output.text(name);
		}, (_, input) -> {
		var flags = input.int(),
			fastPaths = [for (_ in 0...input.count()) input.text()],
			cNativeFunctions = [for (_ in 0...input.count()) input.text()];
		new IrRuntimeSurfaceSummary(flags, fastPaths, cNativeFunctions);
	}), IrRuntimeNeeds.inert, ReadsProviders, IgnoresMethods);
	/**
	 * The runtime surface of an assembled program: the runtime natives its calls need, the C native calls, the concrete enums, the
	 * entry function that runs the static initializers and main, and the program itself (the `runtime-surface` stage of
	 * `IrPipeline.assembly`).
	 */
	public static function finish(assembly:IrAssembly, context:IrPipelineContext,
			?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):IrProgram {
		// What the changes say of the functions given; the program's functions are told only when the cache is reused below.
		var since = IrFunction.versionsGiven(),
			received = changes == null ? 0 : changes.producer,
			told = changes != null && changes.previous != 0 && changes.previousPositions == null
				? changes.current : null,
			toldPrevious = changes == null ? 0 : changes.previous,
			toldPrefix = changes == null ? 0 : changes.prefix,
			toldRun = changes == null ? null : changes.outputRun(assembly.functions.length);
		if (changes != null)
			changes.clear();
		var allFunctions = assembly.functions,
			natives = assembly.natives,
			objects = assembly.objects,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			cNatives = assembly.cNatives,
			entryPoint = context.entryPoint,
			staticInitializers = context.staticInitializers,
			removedByPrune = context.pruned,
			reachedNativesAfterPrune = assembly.reachedNatives;
		var demandPruned = context.demandPruned;
		if (demandPruned != null) {
			if (removedByPrune.isEmpty())
				removedByPrune = demandPruned;
			else if (!demandPruned.isEmpty()) {
				var merged = removedByPrune.copy();
				for (symId in demandPruned.keys())
					merged.set(symId, true);
				removedByPrune = merged;
			}
		}
		var hasInit = staticInitializers.any(fn -> fn.name == "__init");
		var hasUnreachedNeeds = context.unreachedBodies.length > 0 || context.unreachedRuntimeFlags != 0
			|| context.unreachedFastPaths.length > 0;
		var stageMemos = context.stageMemos,
			cache = stageMemos != null && !hasUnreachedNeeds
				? stageMemos.runtimeSurfaceCache.active(stageMemos.checks) : null;
		// Built only when a function's runtime needs change or the surface is rebuilt, so unchanged body edits pay none of it.
		var nativeLookup:Null<IrNativeLookup> = null;
		inline function lookup():IrNativeLookup
			return nativeLookup ?? (nativeLookup = new IrNativeLookup(natives, cNatives, stageMemos));
		if (cache != null && stageMemos != null
			&& cache.entryPoint == entryPoint
			&& cache.hasInit == hasInit
			&& cache.unreachedBodiesEmpty
			&& cache.functionsIn.length == allFunctions.length
			&& IrDeclarationEquality.sameObjects(cache.objectsIn, objects)
			&& IrDeclarationEquality.sameInterfaces(cache.interfacesIn, interfaces)
			&& IrDeclarationEquality.sameEnums(cache.enumsIn, enums)
			&& IrDeclarationEquality.sameStaticFields(cache.staticsIn, staticFields)
			&& IrDeclarationEquality.sameNatives(cache.nativesIn, natives)
			&& IrDeclarationEquality.sameCNatives(cache.cNativesIn, cNatives)) {
			var ok = true, dirty:Array<Int> = [], prevIn = cache.functionsIn;
			// The places among `dirty` whose function needs something else of the runtime than the one it replaces.
			var changedNeeds:Array<Int> = [];
			// Told what changed since the functions `functionsIn` holds, only those and what follows the producer's prefix differ.
			var candidates = told != null && toldPrevious == cache.received ? told : null,
				scanFrom = candidates != null ? toldPrefix : 0;
			inline function holds(i:Int):Bool {
				var fn = allFunctions[i], prev = prevIn[i];
				if (fn == prev)
					return true;
				if (fn.symbol.functionKey() != prev.symbol.functionKey()
					|| (cache.sensitiveEntryNames.exists(fn.symbol.symbolId()) && !IrWalkTables.sameSignature(fn, prev))
					|| cache.cNativeCallerNames.exists(fn.symbol.symbolId()))
					return false;
				if (!IrRuntimeNeeds.same(IrRuntimeNeeds.of(fn, stageMemos), IrRuntimeNeeds.of(prev, stageMemos)))
					changedNeeds.push(i);
				dirty.push(i);
				return true;
			}
			if (candidates != null)
				for (i in candidates) {
					if (i >= scanFrom)
						break;
					if (!holds(i)) {
						ok = false;
						break;
					}
				}
			if (ok)
				for (i in scanFrom...allFunctions.length)
					if (!holds(i)) {
						ok = false;
						break;
					}
			// Functions that need something else leave the surface as it is while every feature and fast path the program needed
			// is still needed by some function, and no other is.
			var shift:Null<IrRuntimeNeedsTally> = null;
			if (ok && changedNeeds.length > 0) {
				var nativesLookup = lookup();
				var tally = cache.tally;
				if (tally == null) {
					tally = new IrRuntimeNeedsTally();
					// The needs' walk holds what it read of each, so none is read again: the session may have swept the records.
					var held = NEEDS_STEP.of(stageMemos);
					for (fn in prevIn) {
						var needs = held.settledSummary(fn.symbol.functionKey(), fn)
							?? IrRuntimeNeeds.of(fn, stageMemos);
						tally.count(needs.resolve(nativesLookup.generation, nativesLookup.callOf), 1);
					}
					stageMemos.runtimeSurfaceCache.changeInPlace();
					cache.tally = tally;
				}
				shift = new IrRuntimeNeedsTally();
				for (i in changedNeeds) {
					var needs = IrRuntimeNeeds.of(allFunctions[i], stageMemos)
						.resolve(nativesLookup.generation, nativesLookup.callOf);
					// A new call of a C native is rewritten, which only making the surface does.
					if (needs.flags & IrRuntimeNeeds.C_NATIVES != 0) {
						ok = false;
						break;
					}
					shift.count(needs, 1);
					shift.count(IrRuntimeNeeds.of(prevIn[i], stageMemos)
						.resolve(nativesLookup.generation, nativesLookup.callOf), -1);
				}
				ok = ok && tally.sameNeededWith(shift);
			}
			if (ok) {
				// The needs' walk is settled with these functions as a build that makes the surface settles it: it holds the functions
				// it last settled, and would keep those an edit replaced for as long as the cache answers.
				var walkProgram = new IrProgram("__entry"),
					walk = NEEDS_STEP.of(stageMemos),
					database = stageMemos.database;
				walkProgram.cNatives = cNatives;
				if (walk.kept(database, walkProgram, allFunctions, cache.givenNatives, [],
					fn -> IrRuntimeNeeds.of(fn, stageMemos), toldRun) == null) {
					// Changed needs read by the walk: it finds the same summary, by the tally, over the same functions.
					var summary = shift != null ? walk.previousResult() : null;
					if (summary == null)
						ok = false;
					else {
						walk.begin(database);
						for (fn in allFunctions)
							walk.summary(fn);
						walk.end(database, summary);
					}
				}
			}
			var nextEnumRun = 0;
			if (ok) {
				nextEnumRun = stageMemos.nextRun();
				var enumRun = cache.enumMentionsRun != 0
					? new compiler.ir.pipeline.IrFunctionPass.IrStageRun(nextEnumRun, cache.enumMentionsRun, dirty)
					: new compiler.ir.pipeline.IrFunctionPass.IrStageRun(nextEnumRun, 0, null);
				var nextEnums = IrEnumRuntimeSpecializations.materialize(enums, allFunctions, objects, staticFields,
					natives, interfaces, cNatives, IrProgramAssembler.RUNTIME_MENTIONS, stageMemos, enumRun);
				ok = IrEnumRuntimeSpecializations.sameEnumArray(nextEnums, cache.enumsOut);
			}
			if (ok) {
				var outProgram = new IrProgram("__entry");
				outProgram.prunedFunctions = removedByPrune;
				outProgram.stubbedFunctions = context.stubbed;
				outProgram.uninitializedGlobals = context.uninitialized;
				outProgram.reachedNatives = reachedNativesAfterPrune;
				outProgram.createdClasses = assembly.dispatchWalk == null ? null : assembly.dispatchWalk.createdClasses;
				outProgram.objects = objects;
				var classIds = context.classIds;
				if (classIds != null)
					outProgram.classIds = classIds;
				outProgram.cNatives = cNatives;
				outProgram.interfaces = interfaces;
				outProgram.staticFields = staticFields;
				outProgram.enums = cache.enumsOut.copy();
				outProgram.natives = cache.nativesOut.copy();
				outProgram.mainFunction = mainOf(allFunctions, entryPoint).name;
				// A function that changed passes through as it is. Its cached input and output change together: a later build that
				// finds the new input unchanged takes its output from the cache.
				stageMemos.runtimeSurfaceCache.changeInPlace();
				cache.enumMentionsRun = nextEnumRun;
				var tally = cache.tally;
				if (shift != null && tally != null)
					tally.add(shift);
				for (idx in dirty) {
					prevIn[idx] = allFunctions[idx];
					cache.functionsOut[idx] = allFunctions[idx];
				}
				cache.received = received;
				var outFns = changes != null ? cache.functionsOut : cache.functionsOut.copy();
				if (changes != null)
					stageMemos.borrowedBaseline = outFns;
				outProgram.functions = outFns;
				// The output is last build's but at the functions that changed, which keep their places, when last build's was the
				// cache's too (`sent`).
				var runNumber = stageMemos.nextRun();
				if (changes != null)
					changes.produced(runNumber, cache.sent, cache.sent != 0 ? dirty : null,
						outProgram.functions.length);
				cache.sent = runNumber;
				var derivedKind = stageMemos.sharedStage("ir-derived", true).functions,
					db = stageMemos.database;
				if (cache.entryDerivedSlot >= 0)
					derivedKind.hold(db, cache.entryDerivedSlot);
				for (slot in cache.cNativeDerivedSlots)
					derivedKind.hold(db, slot);
				stageMemos.stageFacts.markStageLive(db, "runtime-surface:helpers");
				compiler.ir.IrProgramIndex.of(outProgram).adopt(assembly.index);
				return outProgram;
			}
		}
		var functionsInputCopy = stageMemos != null && !stageMemos.checks && !hasUnreachedNeeds
			? allFunctions.copy() : null;
		var cNativeCallerNames = new SymbolMap<Bool>(), cNativeRewritten:Array<IrFunction> = [];
		var program = new IrProgram("__entry");
		var stringFastPathNames:Map<String, Bool> = [];
		program.prunedFunctions = removedByPrune;
		program.stubbedFunctions = context.stubbed;
		program.uninitializedGlobals = context.uninitialized;
		program.reachedNatives = reachedNativesAfterPrune;
		program.createdClasses = assembly.dispatchWalk == null ? null : assembly.dispatchWalk.createdClasses;
		program.objects = objects;
		var classIds = context.classIds;
		if (classIds != null)
			program.classIds = classIds;
		program.cNatives = cNatives;
		var nativesLookup = lookup(),
			cNativeNames = nativesLookup.cNativeNames,
			runtimeSymbols = nativesLookup.runtimeSymbols,
			givenNatives = nativesLookup.givenNatives,
			nativesGeneration = nativesLookup.generation,
			callOf = nativesLookup.callOf;
		var builder = context.passScratch.bodyBuilder;
		// What a function needs of the runtime surface.
		var needFlags = 0;
		inline function take(needs:IrRuntimeNeeds):Void {
			needFlags |= needs.flags;
			if (needs.fastPaths.length > 0)
				for (name in needs.fastPaths)
					stringFastPathNames.set(name, true);
		}
		var cNativeHelpers:Null<compiler.ir.pipeline.IrDerivedHelpers> = null;
		function rewriteCNativeAt(index:Int):Void {
			var fn = allFunctions[index];
			if (allFunctions == assembly.functions)
				allFunctions = allFunctions.copy();
			cNativeCallerNames.set(fn.symbol.symbolId(), true);
			if (stageMemos == null)
				allFunctions[index] = cNativeCalls(fn.encodedBody(), cNativeNames, builder);
			else {
				var helpers = cNativeHelpers;
				if (helpers == null) {
					helpers = new compiler.ir.pipeline.IrDerivedHelpers("runtime-surface", stageMemos);
					helpers.print = (_, name) -> cNativeNames.exists(name) ? "c-native" : "";
					cNativeHelpers = helpers;
				}
				var calls = IrRuntimeNeeds.of(fn, stageMemos).calls;
				var rewritten = helpers.make(fn.name, reader -> {
					for (callee in calls)
						reader.read(0, callee);
					return cNativeCalls(fn.encodedBody(), cNativeNames, builder);
				}, fn.version);
				allFunctions[index] = rewritten;
				cNativeRewritten.push(rewritten);
			}
		}
		if (stageMemos != null && !hasUnreachedNeeds) {
			var walk = NEEDS_STEP.of(stageMemos),
				walkProgram = new IrProgram("__entry");
			walkProgram.cNatives = program.cNatives;
			var summary = walk.kept(stageMemos.database, walkProgram, allFunctions, givenNatives, [],
				fn -> IrRuntimeNeeds.of(fn, stageMemos), toldRun);
			if (summary == null) {
				walk.begin(stageMemos.database);
				IrRuntimeNeeds.readAhead(walk.unsummarized(allFunctions), stageMemos);
				var cNativeSet:Array<String> = [];
				for (index in 0...allFunctions.length) {
					var fn = allFunctions[index],
						whole = walk.summary(fn).resolve(nativesGeneration, callOf);
					take(whole);
					if (whole.flags & IrRuntimeNeeds.C_NATIVES != 0 && program.cNatives.length > 0)
						cNativeSet.push(fn.name);
				}
				var fastPaths = [for (name in stringFastPathNames.keys()) name];
				std.Comparison.sort(fastPaths);
				summary = new IrRuntimeSurfaceSummary(needFlags, fastPaths, cNativeSet);
				walk.end(stageMemos.database, summary);
			} else {
				needFlags = summary.flags;
				for (name in summary.fastPaths)
					stringFastPathNames.set(name, true);
			}
			if (summary.cNativeFunctions.length > 0 && program.cNatives.length > 0) {
				var cSet:Map<String, Bool> = [for (name in summary.cNativeFunctions) name => true];
				for (index in 0...allFunctions.length)
					if (cSet.exists(allFunctions[index].name))
						rewriteCNativeAt(index);
			}
		} else {
			// What a function needs: its own and its calls', read as this program's natives; the flags of all of them.
			function takeFunction(fn:IrFunction):Int {
				if (stageMemos == null || fn.version == 0) {
					var flags = needsOf(fn.encodedBody(), callee -> {
						var needs = callOf(callee.name);
						take(needs);
						needs.flags;
					});
					needFlags |= flags;
					return flags;
				}
				var whole = IrRuntimeNeeds.of(fn, stageMemos).resolve(nativesGeneration, callOf);
				take(whole);
				return whole.flags;
			}
			if (stageMemos != null)
				IrRuntimeNeeds.readAhead(allFunctions, stageMemos);
			var readFlags = stageMemos == null
				? readNeeds(allFunctions, cNativeNames, runtimeSymbols, stringFastPathNames) : null;
			for (index in 0...allFunctions.length) {
				var fn = allFunctions[index], flags = readFlags == null ? takeFunction(fn) : readFlags[index];
				needFlags |= flags;
				if (flags & IrRuntimeNeeds.C_NATIVES != 0 && program.cNatives.length > 0)
					rewriteCNativeAt(index);
			}
			// A live layout's natives come before every function slot, so its runtime surface is what the declared program needs: a
			// function a later edit reaches then calls only natives the running module has. What C natives a body calls is its own.
			for (fn in context.unreachedBodies)
				takeFunction(fn);
			needFlags |= context.unreachedRuntimeFlags;
			for (name in context.unreachedFastPaths)
				stringFastPathNames.set(name, true);
		}
		program.interfaces = interfaces;
		compiler.ir.IrProgramIndex.of(program).adopt(assembly.index);
		var coldEnumRunNum = stageMemos != null ? stageMemos.nextRun() : 0;
		var coldEnumRun = coldEnumRunNum != 0
			? new compiler.ir.pipeline.IrFunctionPass.IrStageRun(coldEnumRunNum, 0, null) : null;
		program.enums = IrEnumRuntimeSpecializations.materialize(enums, allFunctions,
			objects,
			staticFields, natives,
			interfaces, cNatives,
			IrProgramAssembler.RUNTIME_MENTIONS, stageMemos, coldEnumRun);
		program.staticFields = staticFields;
		var needsStringRuntime = needFlags & IrRuntimeNeeds.STRING != 0;
		declareCoreNatives(program, natives, needFlags);
		if (needFlags & IrRuntimeNeeds.ARRAY != 0)
			ensureArrayRuntime(program, needFlags & IrRuntimeNeeds.TYPED_REF_ARRAY != 0,
				needFlags & IrRuntimeNeeds.ARRAY_CAST != 0, needFlags & IrRuntimeNeeds.ANY_ARRAY != 0);
		declareStringFastPaths(program, natives, stringFastPathNames);
		if (needsStringRuntime)
			program.natives.push({
				name: "__string_concat",
				library: "haxeon_runtime",
				symbol: "__string_concat",
				arguments: [Bytes, Bytes],
				result: Bytes
			});
		if (needsStringRuntime)
			declareStringOperations(program);
		for (native in natives)
			program.natives.push(native);
		for (fn in allFunctions)
			program.functions.push(fn);
		var mainFunction = mainOf(allFunctions, entryPoint);
		program.mainFunction = mainFunction.name;
		var entryFn = synthesizeEntry(allFunctions, mainFunction, staticInitializers, stageMemos,
			context.profile.kind == compiler.ir.pipeline.TargetProfile.TargetKind.HashLink);
		program.functions.push(entryFn);
		if (stageMemos != null)
			stageMemos.settle("runtime-surface", program.functions, since, context.passScratch.bodyBuilder, 0);
		if (functionsInputCopy != null && stageMemos != null && !stageMemos.checks
			&& !hasUnreachedNeeds) {
			var sensitiveEntryNames = new SymbolMap<Bool>();
			sensitiveEntryNames.set(SymbolTable.intern(entryPoint == null ? "main" : entryPoint), true);
			sensitiveEntryNames.set(SymbolTable.intern("Main.main"), true);
			sensitiveEntryNames.set(SymbolTable.intern(StdlibNames.RUNTIME_ERROR_INSTALL), true);
			var derivedQueries = stageMemos.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				cNativeDerivedSlots:Array<Int> = [];
			for (fn in cNativeRewritten) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey("runtime-surface", fn.symbol.functionKey()));
				if (slot >= 0)
					cNativeDerivedSlots.push(slot);
			}
			var entryDerivedSlot = derivedKind.slotOf(derivedQueries.sharedKey("runtime-surface",
				entryFn.symbol.functionKey()));
			var runNumber = stageMemos.nextRun();
			if (changes != null) {
				if (cache != null && cache.sent != 0)
					changes.diffOutputs(runNumber, cache.sent, cache.functionsOut, program.functions,
						program.functions.length);
				else
					changes.produced(runNumber, 0, null, program.functions.length);
			}
			stageMemos.runtimeSurfaceCache.set({
				received: received,
				sent: runNumber,
				enumMentionsRun: coldEnumRunNum,
				entryPoint: entryPoint,
				hasInit: hasInit,
				unreachedBodiesEmpty: true,
				tally: null,
				objectsIn: objects.copy(),
				interfacesIn: interfaces.copy(),
				enumsIn: enums.copy(),
				staticsIn: staticFields.copy(),
				nativesIn: natives.copy(),
				cNativesIn: cNatives.copy(),
				givenNatives: givenNatives,
				functionsIn: functionsInputCopy,
				sensitiveEntryNames: sensitiveEntryNames,
				cNativeCallerNames: cNativeCallerNames,
				cNativeDerivedSlots: cNativeDerivedSlots,
				entryDerivedSlot: entryDerivedSlot,
				enumsOut: program.enums.copy(),
				nativesOut: program.natives.copy(),
				functionsOut: program.functions.copy()
			});
		}
		return program;
	}

	/**
	 * Registers every standard `haxeon_runtime` native that `program.functions` call and `program.natives` does not yet declare.
	 * Gives hand-built test programs the same runtime native registration `IrRuntimeSurface.assemble` uses.
	 */
	public static function ensureRuntimeNatives(program:IrProgram):Void {
		var existing = program.natives.copy(),
			needFlags = 0,
			stringFastPathNames:Map<String, Bool> = [];
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					switch body.opcode(row) {
						case IrOpcode.Call:
							var needs = IrRuntimeNeeds.ofCall(false, body.symbol(row).name);
							needFlags |= needs.flags;
							for (name in needs.fastPaths)
								stringFastPathNames.set(name, true);
						case IrOpcode.IteratorNext
							if (IrTypeTools.isDynamic(body.valueType(body.output(row)))
							|| body.valueType(body.output(row)).match(Structure(_))):
							needFlags |= IrRuntimeNeeds.ARRAY | IrRuntimeNeeds.ANY_ARRAY;
						case IrOpcode.Unreachable:
							needFlags |= IrRuntimeNeeds.UNREACHABLE;
						case IrOpcode.FloatUnary:
							needFlags |= IrRuntimeNeeds.FLOAT_UNARY;
						default:
					}
					row = body.nextRow(row);
				}
			}
		}
		var staged = new IrProgram(program.entryPoint);
		staged.objects = program.objects;
		declareCoreNatives(staged, existing, needFlags);
		if (needFlags & IrRuntimeNeeds.ARRAY != 0)
			ensureArrayRuntime(staged, needFlags & IrRuntimeNeeds.TYPED_REF_ARRAY != 0,
				needFlags & IrRuntimeNeeds.ARRAY_CAST != 0, needFlags & IrRuntimeNeeds.ANY_ARRAY != 0);
		declareStringFastPaths(staged, existing, stringFastPathNames);
		if (needFlags & IrRuntimeNeeds.STRING != 0) {
			staged.natives.push({
				name: "__string_concat",
				library: "haxeon_runtime",
				symbol: "__string_concat",
				arguments: [Bytes, Bytes],
				result: Bytes
			});
			declareStringOperations(staged);
		}
		var seen:Map<String, Bool> = [for (native in program.natives) native.name => true];
		for (native in staged.natives)
			if (!seen.exists(native.name)) {
				seen.set(native.name, true);
				program.natives.push(native);
			}
	}

	static function declareCoreNatives(program:IrProgram, natives:Array<IrNative>, needFlags:Int):Void {
		program.natives.push({
			name: "__exit",
			library: "std",
			symbol: "sys_exit",
			arguments: [I32],
			result: Void
		});
		// A loop over a map whose entries moved translates its position and end through its walk record (ADR 0029).
		if (needFlags & IrRuntimeNeeds.MAP_WALK != 0 && !hasNative(natives, RuntimeType.WALK_TRANSLATE)) {
			program.natives.push({
				name: RuntimeType.WALK_TRANSLATE,
				library: "haxeon_runtime",
				symbol: RuntimeType.WALK_TRANSLATE,
				arguments: [Abstract(SymbolTable.intern(RuntimeType.MAP_WALK)), I32],
				result: I32
			});
			program.natives.push({
				name: RuntimeType.WALK_SUCCESSOR,
				library: "haxeon_runtime",
				symbol: RuntimeType.WALK_SUCCESSOR,
				arguments: [Abstract(SymbolTable.intern(RuntimeType.MAP_WALK))],
				result: Abstract(SymbolTable.intern(RuntimeType.MAP_WALK))
			});
		}
		if (needFlags & IrRuntimeNeeds.UNREACHABLE != 0 && !hasNative(natives, "__unreachable"))
			program.natives.push({
				name: "__unreachable",
				library: "haxeon_runtime",
				symbol: "__unreachable",
				arguments: [],
				result: Void
			});
		if (needFlags & IrRuntimeNeeds.FLOAT_UNARY != 0) {
			if (!hasNative(natives, "__math_sqrt"))
				program.natives.push({
					name: "__math_sqrt",
					library: "haxeon_runtime",
					symbol: "__math_sqrt",
					arguments: [F64],
					result: F64
				});
			if (!hasNative(natives, "__math_abs"))
				program.natives.push({
					name: "__math_abs",
					library: "haxeon_runtime",
					symbol: "__math_abs",
					arguments: [F64],
					result: F64
				});
		}
		// IR passes emit dynamic equality (`IrValueDynamicDispatch`, `IrEnumDynamicDispatch`) where no typed code declared it.
		if (needFlags & IrRuntimeNeeds.DYNAMIC_EQUALITY != 0 && !hasNative(natives, "__dynamic_equal"))
			program.natives.push({
				name: "__dynamic_equal",
				library: "haxeon_runtime",
				symbol: "__dynamic_equal",
				arguments: [Dyn, Dyn],
				result: Bool
			});
		// A sized integer boxes with its width (`IrInstructions.toDynSized`).
		if (needFlags & IrRuntimeNeeds.SIZED_BOX != 0)
			IrInstructions.declareSizedBoxes(program.natives);
		if (needFlags & IrRuntimeNeeds.RUNTIME_FAIL != 0
			&& !hasNative(natives, compiler.ir.IrRuntimeFailure.NAME))
			compiler.ir.IrRuntimeFailure.declare(program.natives);
		if (needFlags & IrRuntimeNeeds.DYNAMIC_OBJECT_TYPE_ID != 0 && !hasNative(natives, "__dynamic_object_type_id"))
			program.natives.push({
				name: "__dynamic_object_type_id",
				library: "haxeon_runtime",
				symbol: "__dynamic_object_type_id",
				arguments: [Dyn],
				result: I32
			});
		if (needFlags & IrRuntimeNeeds.EXCEPTION != 0)
			program.natives.push({
				name: "__exception_matches",
				library: "haxeon_runtime",
				symbol: "__exception_matches",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needFlags & IrRuntimeNeeds.TYPE_TEST != 0)
			program.natives.push({
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needFlags & IrRuntimeNeeds.CLOSURE_TYPE_TEST != 0)
			program.natives.push({
				name: "__closure_is_of_type",
				library: "haxeon_runtime",
				symbol: "__closure_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
		if (needFlags & IrRuntimeNeeds.EXACT_TYPE_TEST != 0 && !hasNative(natives, "__std_is_exact_type"))
			program.natives.push({
				name: "__std_is_exact_type",
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			});
	}

	/**
	 * The flags of what each of `functions` needs of the runtime surface, outside a session, read on the IR threads; the string fast
	 * paths they need are added to `fastPaths`, whose order means nothing (`declareStringFastPaths`).
	 */
	static function readNeeds(functions:Array<IrFunction>, cNativeNames:Map<String, Bool>,
			runtimeSymbols:Map<String, String>, fastPaths:Map<String, Bool>):Array<Int> {
		var count = functions.length, flags:Array<Int> = [], lock = new std.thread.Mutex();
		flags.resize(count);
		// Each thread works out what a call of a name needs once.
		compiler.core.Parallel.forEachWith(count, IrColdReads.threads(count), () -> new Map<Int, Int>(),
			(index, known) -> flags[index] = needsOf(functions[index].encodedBody(), callee -> {
				var call = known.get(callee.id);
				if (call == null) {
					var needs = IrRuntimeNeeds.ofCall(cNativeNames.exists(callee.name),
						runtimeSymbols.get(callee.name) ?? callee.name);
					call = needs.flags;
					known.set(callee.id, needs.flags);
					if (needs.fastPaths.length > 0) {
						lock.acquire();
						for (name in needs.fastPaths)
							fastPaths.set(name, true);
						lock.release();
					}
				}
				call;
			}));
		return flags;
	}

	/** The flags of what `body` needs, those of a call of a name given by `callOf`. */
	static function needsOf(body:compiler.ir.IrBody, callOf:(compiler.ir.IrSymbol) -> Int):Int {
		var flags = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						flags |= callOf(body.symbol(row));
					case IrOpcode.IteratorNext
						if (IrTypeTools.isDynamic(body.valueType(body.output(row)))
						|| body.valueType(body.output(row)).match(Structure(_))):
						flags |= IrRuntimeNeeds.ARRAY | IrRuntimeNeeds.ANY_ARRAY;
					case IrOpcode.Unreachable:
						flags |= IrRuntimeNeeds.UNREACHABLE;
					case IrOpcode.FloatUnary:
						flags |= IrRuntimeNeeds.FLOAT_UNARY;
					default:
				}
				row = body.nextRow(row);
			}
		}
		return flags;
	}

	static function declareStringFastPaths(program:IrProgram, natives:Array<IrNative>,
			stringFastPathNames:Map<String, Bool>):Void {
		var fastPathNames = [for (name in stringFastPathNames.keys()) name];
		std.Comparison.sort(fastPathNames);
		for (name in fastPathNames)
			if (!hasNative(natives, name)) {
				var operands = name == "__string_from_int" ? [I32] : name == "__int64_to_string" ? [I64] : name
					== "__string_from_f64"
					? [F64] : [
						for (_ in 0...(NumberText.parseIntPrefix(name.removePrefix("__string_concat"))
							?? throw new InternalError('No arity in $name'))) Bytes
					];
				program.natives.push({
					name: name,
					library: "haxeon_runtime",
					symbol: name,
					arguments: operands,
					result: Bytes
				});
			}
	}

	static function declareStringOperations(program:IrProgram):Void {
		program.natives.push({
			name: "__string_equal",
			library: "haxeon_runtime",
			symbol: "__string_equal",
			arguments: [Bytes, Bytes],
			result: Bool
		});
		program.natives.push({
			name: "__string_hash",
			library: "haxeon_runtime",
			symbol: "__string_hash",
			arguments: [Bytes],
			result: I32
		});
		program.natives.push({
			name: "__string_from_char_code",
			library: "haxeon_runtime",
			symbol: "__string_from_char_code",
			arguments: [I32],
			result: Bytes
		});
	}

	/** The function the program starts at: `entryPoint`, or without one `main` of a program typed as parsed, else `Main.main`. */
	static function mainOf(allFunctions:Array<IrFunction>, entryPoint:Null<String>):IrFunction {
		var found:Null<IrFunction> = null;
		for (fn in allFunctions)
			if (entryPoint == null ? (fn.name == "main" || fn.name == "Main.main") : fn.name == entryPoint)
				found = fn;
		if (found == null)
			throw new InternalError('IR program has no executable entry point "${entryPoint == null ? "main" : entryPoint}"');
		return found;
	}

	static function synthesizeEntry(allFunctions:Array<IrFunction>, mainFunction:IrFunction,
			staticInitializers:Array<IrFunction>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>, installsRuntimeError:Bool):IrFunction {
		var hasInit = staticInitializers.any(fn -> fn.name == "__init");
		// HashLink's runtime throws a failed check through the hook `install` gives it; a Wasm check calls `raise` itself.
		var hasRuntimeErrorInstall = installsRuntimeError
			&& allFunctions.any(fn -> fn.name == StdlibNames.RUNTIME_ERROR_INSTALL);
		function makeEntry():IrFunction {
			var entry = new IrBuilder();
			// First, so a failed runtime check anywhere after, initialization included, throws a `RuntimeError` (ADR 0033).
			if (hasRuntimeErrorInstall)
				entry.call(StdlibNames.RUNTIME_ERROR_INSTALL, [], Void);
			// The initializers can be a live build's field migrations alone, with no static initialization to run (`__init`).
			if (hasInit)
				entry.call("__init", [], Void);
			var result = entry.call(mainFunction.name, [], mainFunction.result);
			if ((switch (mainFunction.result) {
				case I32: true;
				default: false;
			}))
				result = entry.call("__exit", [result], Void);
			entry.returnValue(result);
			return entry.finish("__entry", Void, Ordinary);
		}
		if (stageMemos == null)
			return makeEntry();
		var entryHelper = new compiler.ir.pipeline.IrDerivedHelpers("runtime-surface", stageMemos);
		var entrySpec = (hasRuntimeErrorInstall ? "1:" : "0:") + (hasInit ? "1:" : "0:") + mainFunction.name + ":"
			+ compiler.ir.IrTypeIdentity.text(mainFunction.result);
		entryHelper.print = (_, _) -> entrySpec;
		return entryHelper.make("__entry", reader -> {
			reader.read(1, "__entry");
			return makeEntry();
		});
	}

	/** `body`'s function with its calls of C natives (`names`) made C native calls: in place, or on a copy when a cache holds the body. */
	static function cNativeCalls(body:IrBody, names:Map<String, Bool>, builder:IrBodyBuilder):IrFunction {
		var edited = body.forEditing(builder);
		for (block in 0...edited.blockCount()) {
			var row = edited.firstRow(block);
			while (row >= 0) {
				if (edited.opcode(row) == IrOpcode.Call && names.exists(edited.symbol(row).name))
					edited.setOperation(row, IrOpcode.CNativeCall, edited.aux(row));
				row = edited.nextRow(row);
			}
		}
		return IrFunction.ofOwnedBody(edited);
	}

	/** Add the concrete storage operations required by dynamic array views. */
	public static function ensureArrayRuntime(program:IrProgram, needsTypedRefArrayRuntime:Bool,
			needsArrayCastRuntime:Bool, needsAnyArrayRuntime:Bool):Void {
		var existing:Map<String, Bool> = [for (native in program.natives) native.name => true],
			before = program.natives.length;
		for (kind in IrArrayNatives.KINDS) {
			var name = "__array_alloc_" + kind.name;
			program.natives.push({
				name: name,
				library: "haxeon_runtime",
				symbol: name,
				arguments: [I32],
				result: Array(kind.type)
			});
		}
		if (needsTypedRefArrayRuntime)
			program.natives.push({
				name: "__array_alloc_typed_ref",
				library: "haxeon_runtime",
				symbol: "__array_alloc_typed_ref",
				arguments: [I32, TypeRef],
				result: Array(Dyn)
			});
		if (needsArrayCastRuntime)
			program.natives.push({
				name: "__array_check_cast",
				library: "haxeon_runtime",
				symbol: "__array_check_cast",
				arguments: [Array(Dyn), TypeRef],
				result: Array(Dyn),
				generatedFunctionDependencies: [StdlibNames.WASM_STRINGS_INT_TO_STRING]
			});
		var arrayKinds = IrArrayNatives.KINDS.copy();
		// Array<Dynamic> views may alias any storage; emitted for targets with exact array storage.
		if (needsAnyArrayRuntime) {
			arrayKinds.push({name: "any", type: Dyn});
			program.natives.push({
				name: "__array_get_any",
				library: "haxeon_runtime",
				symbol: "__array_get_any",
				arguments: [Array(Dyn), I32],
				result: Dyn
			});
			program.natives.push({
				name: "__array_remove_at_any",
				library: "haxeon_runtime",
				symbol: "__array_remove_at_any",
				arguments: [Array(Dyn), I32],
				result: Void
			});
			program.natives.push({
				name: "__array_set_any",
				library: "haxeon_runtime",
				symbol: "__array_set_any",
				arguments: [Array(Dyn), I32, Dyn],
				result: Void,
				generatedFunctionDependencies: [StdlibNames.WASM_STRINGS_INT_TO_STRING]
			});
		}
		for (entry in arrayKinds) {
			// A value passes in its compute type; a sized integer element is stored at its own width.
			var arrayType:IrType = Array(entry.type), value = IrTypeTools.valueType(entry.type);
			program.natives.push({
				name: '__array_copy_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_copy_${entry.name}',
				arguments: [arrayType],
				result: arrayType
			});
			if (entry.name == "bytes")
				program.natives.push({
					name: "__array_join_bytes",
					library: "haxeon_runtime",
					symbol: "__array_join_bytes",
					arguments: [arrayType, Bytes],
					result: Bytes
				});
			var anyIndexDep = entry.name == "any" ? [StdlibNames.WASM_STRINGS_INT_TO_STRING] : null;
			program.natives.push({
				name: '__array_concat_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_concat_${entry.name}',
				arguments: [arrayType, arrayType],
				result: arrayType,
				generatedFunctionDependencies: anyIndexDep
			});
			program.natives.push({
				name: '__array_slice_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_slice_${entry.name}',
				arguments: [arrayType, I32, I32],
				result: arrayType
			});
			program.natives.push({
				name: '__array_splice_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_splice_${entry.name}',
				arguments: [arrayType, I32, I32],
				result: arrayType
			});
			if (entry.name != "any")
				program.natives.push({
					name: '__array_index_of_${entry.name}',
					library: "haxeon_runtime",
					symbol: '__array_index_of_${entry.name}',
					arguments: [arrayType, value],
					result: I32
				});
			program.natives.push({
				name: '__array_push_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_push_${entry.name}',
				arguments: [arrayType, value],
				result: I32,
				generatedFunctionDependencies: anyIndexDep
			});
			program.natives.push({
				name: '__array_unshift_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_unshift_${entry.name}',
				arguments: [arrayType, value],
				result: I32,
				generatedFunctionDependencies: anyIndexDep
			});
			program.natives.push({
				name: '__array_insert_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_insert_${entry.name}',
				arguments: [arrayType, I32, value],
				result: Void,
				generatedFunctionDependencies: anyIndexDep
			});
			program.natives.push({
				name: '__array_pop_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_pop_${entry.name}',
				arguments: [arrayType],
				result: value
			});
			program.natives.push({
				name: '__array_shift_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_shift_${entry.name}',
				arguments: [arrayType],
				result: value
			});
			program.natives.push({
				name: '__array_resize_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_resize_${entry.name}',
				arguments: [arrayType, I32],
				result: Void
			});
			if (entry.name != "any")
				program.natives.push({
					name: '__array_remove_${entry.name}',
					library: "haxeon_runtime",
					symbol: '__array_remove_${entry.name}',
					arguments: [arrayType, value],
					result: Bool
				});
			program.natives.push({
				name: '__array_reverse_${entry.name}',
				library: "haxeon_runtime",
				symbol: '__array_reverse_${entry.name}',
				arguments: [arrayType],
				result: Void
			});
		}
		var added = program.natives.splice(before, program.natives.length - before);
		for (native in added)
			if (!existing.exists(native.name)) {
				existing.set(native.name, true);
				program.natives.push(native);
			}
	}

	static function hasNative(natives:Array<IrNative>, name:String):Bool {
		for (native in natives)
			if (native.name == name)
				return true;
		return false;
	}
}

/**
 * What one function needs of the runtime surface (`IrRuntimeSurface.finish`): what its instructions need, and the functions it
 * calls by the names they were declared as, which `finish` reads as the program's natives (`ofCall`). It depends on the function's
 * body alone, so a session keeps it by the function, with the store (`RUNTIME_NEEDS`).
 */
class IrRuntimeNeeds {
	public static inline final EXCEPTION = 2;
	public static inline final TYPE_TEST = 4;
	public static inline final CLOSURE_TYPE_TEST = 8;
	public static inline final DYNAMIC_EQUALITY = 16;
	public static inline final DYNAMIC_OBJECT_TYPE_ID = 32;
	public static inline final EXACT_TYPE_TEST = 64;
	public static inline final ARRAY = 512;
	public static inline final TYPED_REF_ARRAY = 1024;
	public static inline final ARRAY_CAST = 2048;
	public static inline final ANY_ARRAY = 4096;
	public static inline final STRING = 8192;
	public static inline final UNREACHABLE = 16384;
	public static inline final C_NATIVES = 32768;
	public static inline final SIZED_BOX = 65536;
	public static inline final MAP_WALK = 131072;
	public static inline final RUNTIME_FAIL = 262144;
	public static inline final FLOAT_UNARY = 524288;

	public var flags(default, null) = 0;
	public var fastPaths(default, null):Array<String> = [];

	/** The functions it calls, each once, by the names they were declared as. */
	public var calls(default, null):Array<String> = [];

	/** Its needs with its calls' (`resolve`), and the generation of the natives they were read against; -1 for none. */
	var resolved:Null<IrRuntimeNeeds> = null;

	var resolvedFor = -1;

	function new() {}

	/**
	 * Its needs with those of its calls, each read as the program's natives by `call` (`ofCall`). Worked out again only when the
	 * program's natives are another generation than they were last (`IrStageMemos.runtimeNatives`; -1, outside a session, every
	 * time), so a build reads the calls of the functions it changed, not the program's.
	 */
	public function resolve(natives:Int, call:(String) -> IrRuntimeNeeds):IrRuntimeNeeds {
		var known = resolved;
		if (known != null && natives >= 0 && resolvedFor == natives)
			return known;
		var wholeFlags = flags;
		var extraFastPaths:Null<Array<String>> = null;
		for (declared in calls) {
			var needs = call(declared);
			wholeFlags |= needs.flags;
			for (name in needs.fastPaths)
				if (!fastPaths.contains(name)) {
					if (extraFastPaths == null)
						extraFastPaths = fastPaths.copy();
					once(extraFastPaths, name);
				}
		}
		if (wholeFlags == flags && extraFastPaths == null) {
			resolved = this;
			resolvedFor = natives;
			return this;
		}
		var whole = new IrRuntimeNeeds();
		whole.flags = wholeFlags;
		for (name in (extraFastPaths ?? fastPaths))
			once(whole.fastPaths, name);
		whole.sealed();
		resolved = whole;
		resolvedFor = natives;
		return whole;
	}

	/** What `fn` needs of the runtime: in a session kept by the function (`RUNTIME_NEEDS`), else read from its body now. */
	public static function of(fn:IrFunction, stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrRuntimeNeeds
		return (stageMemos == null
			|| fn.version == 0) ? read(fn) : IrProgramAssembler.RUNTIME_NEEDS.of(stageMemos).made(fn, read);

	/** Reads on the IR threads what those of `functions` need that the session does not keep (`IrFunctionValues.readAhead`). */
	public static function readAhead(functions:Array<IrFunction>, stageMemos:compiler.ir.reuse.IrStageMemos):Void
		IrProgramAssembler.RUNTIME_NEEDS.of(stageMemos).readAhead(functions, stageMemos, () -> read);

	/**
		What a call needs that reaches the runtime native `name`, of a function that is a C native when `cNative`.
	 **/
	public static function ofCall(cNative:Bool, name:String):IrRuntimeNeeds {
		var needs = new IrRuntimeNeeds(), flags = 0;
		if (cNative)
			flags |= C_NATIVES;
		if (name == "__exception_matches")
			flags |= EXCEPTION;
		if (name == "__std_is_of_type")
			flags |= TYPE_TEST;
		if (name == "__closure_is_of_type")
			flags |= CLOSURE_TYPE_TEST;
		if (name == "__dynamic_equal")
			flags |= DYNAMIC_EQUALITY;
		if (name == RuntimeType.WALK_TRANSLATE || name == RuntimeType.WALK_SUCCESSOR)
			flags |= MAP_WALK;
		if (name == "__dynamic_object_type_id")
			flags |= DYNAMIC_OBJECT_TYPE_ID;
		if (name == compiler.ir.IrRuntimeFailure.NAME)
			flags |= RUNTIME_FAIL;
		if (name == "__std_is_exact_type")
			flags |= EXACT_TYPE_TEST;
		if (name.startsWith(IrInstructions.SIZED_BOX_PREFIX))
			flags |= SIZED_BOX;
		if (name == IrArrayFactory.NAME || name.startsWith("__array_"))
			flags |= ARRAY;
		if (name == "__array_alloc_typed_ref")
			flags |= TYPED_REF_ARRAY;
		if (name == "__array_check_cast")
			flags |= ARRAY_CAST;
		if (name.startsWith("__array_") && name.endsWith("_any"))
			flags |= ANY_ARRAY;
		if (name == "__string_concat" || name == "__string_equal" || name == "__string_hash"
			|| name == "__string_from_char_code" || name == "__string_to_lower_case"
			|| name == "__string_to_upper_case")
			flags |= STRING;
		if (name == "__string_from_int" || name == "__int64_to_string" || name == "__string_from_f64"
			|| (name.startsWith("__string_concat") && name != "__string_concat"))
			once(needs.fastPaths, name);
		needs.flags = flags;
		return needs.sealed();
	}

	public static function same(left:IrRuntimeNeeds, right:IrRuntimeNeeds):Bool
		return left.flags == right.flags && left.calls.join(",") == right.calls.join(",");

	/** Whether `needs` gives `IrRuntimeSurface.NEEDS_STEP` nothing (`IrWalkMemo.inertWhen`). */
	public static function inert(needs:IrRuntimeNeeds):Bool
		return needs.flags == 0 && needs.calls.length == 0;

	public static function write(needs:IrRuntimeNeeds, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(needs.flags);
		output.count(needs.calls.length);
		for (name in needs.calls)
			output.text(name);
	}

	public static function readStored(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrRuntimeNeeds {
		var needs = new IrRuntimeNeeds();
		needs.flags = input.int();
		for (_ in 0...input.count())
			needs.calls.push(input.text());
		return needs.sealed();
	}

	@:processWide("an empty list, only ever read")
	static final NO_NAMES:Array<String> = [];

	/** Holds shared empty lists in place of its own: nothing is added to a record once it is read. */
	function sealed():IrRuntimeNeeds {
		if (fastPaths.length == 0)
			fastPaths = NO_NAMES;
		if (calls.length == 0)
			calls = NO_NAMES;
		return this;
	}

	static function once(list:Array<String>, name:String):Void
		if (list.indexOf(name) < 0)
			list.push(name);

	/**
	 * Conservatively collects runtime surface flags and string fast paths from a `TypedFunction` whose IR was deferred on a live
	 * build, so reaching it in a later live edit finds every runtime native already declared before function slots.
	 */
	public static function scanTyped(fn:compiler.types.TypedAst.TypedFunction, runtimeSymbols:Map<String, String>,
			fastPaths:Map<String, Bool>):Int {
		var body = fn.body;
		if (body == null)
			return 0;
		var flags = 0;
		inline function addCall(declared:String):Void {
			var resolved = runtimeSymbols.get(declared) ?? declared;
			var needs = ofCall(false, resolved);
			flags |= needs.flags;
			for (fp in needs.fastPaths)
				fastPaths.set(fp, true);
			if (resolved == "__std_string" || resolved == StdlibNames.VALUE_TEXT_OF) {
				flags |= STRING;
				fastPaths.set("__string_from_int", true);
				fastPaths.set("__int64_to_string", true);
				fastPaths.set("__string_from_f64", true);
			}
		}
		var stmtCount = body.stmtCount();
		for (s in 0...stmtCount)
			switch body.stmtKindAt(s) {
				case STry:
					flags |= EXCEPTION;
				case SIndexAssign:
					flags |= ARRAY | ANY_ARRAY;
				case SForIn:
					flags |= MAP_WALK | ARRAY | ANY_ARRAY;
				case SFieldAssign:
					if (body.types[body.exprTypeAt(body.stmtArg0At(s))].match(TDynamic))
						flags |= DYNAMIC_OBJECT_TYPE_ID;
				default:
			}
		var exprCount = body.exprCount;
		for (e in 0...exprCount)
			switch body.exprKindAt(e) {
				case KCall | KCNativeCall:
					addCall(body.strings[body.exprArg0At(e)]);
				case KTypeTest:
					flags |= TYPE_TEST | EXACT_TYPE_TEST | CLOSURE_TYPE_TEST;
				case KEqual:
					flags |= DYNAMIC_EQUALITY | STRING;
				case KAdd:
					if (body.types[body.exprTypeAt(e)].match(TString)) {
						flags |= STRING;
						// Target lowering fuses chains of 3..8 string concatenations into `__string_concat3`..`8`.
						var chain = 2, cur = body.exprArg0At(e);
						while (chain < 8 && body.exprKindAt(cur) == KAdd
							&& body.types[body.exprTypeAt(cur)].match(TString)) {
							chain++;
							cur = body.exprArg0At(cur);
						}
						if (chain >= 3)
							fastPaths.set("__string_concat" + chain, true);
					}
				case KStringFromCharCode:
					flags |= STRING;
				case KNewArray | KArrayLiteral | KArrayComprehension | KIndex | KArrayLength | KArrayPush
					| KArrayUnshift | KArrayPop | KArraySort | KCollectionCall:
					flags |= ARRAY | TYPED_REF_ARRAY | ANY_ARRAY | ARRAY_CAST;
				case KCast | KAbiCast:
					if (body.types[body.exprTypeAt(e)].match(TArray(_)))
						flags |= ARRAY | ARRAY_CAST | ANY_ARRAY;
				case KUnreachable:
					flags |= UNREACHABLE;
				case KField | KPostfixField:
					if (body.types[body.exprTypeAt(body.exprArg0At(e))].match(TDynamic))
						flags |= DYNAMIC_OBJECT_TYPE_ID;
				default:
			}
		return flags;
	}

	static function read(fn:IrFunction):IrRuntimeNeeds {
		var body = fn.encodedBody(), needs = new IrRuntimeNeeds(), flags = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						once(needs.calls, body.symbol(row).name);
					case IrOpcode.NewArray:
						flags |= ARRAY;
						var element = switch body.valueType(body.output(row)) {
							case Array(e): e;
							default: Dyn;
						};
						if (!IrTypeTools.isDynamic(element) && IrArrayNatives.kindOf(element) == "ref")
							flags |= TYPED_REF_ARRAY;
					// Dynamic and structure iterators read through the storage element type, like Array<Dynamic> reads.
					case IrOpcode.IteratorNext
						if (IrTypeTools.isDynamic(body.valueType(body.output(row)))
						|| body.valueType(body.output(row)).match(Structure(_))):
						flags |= ARRAY | ANY_ARRAY;
					case IrOpcode.Unreachable:
						flags |= UNREACHABLE;
					case IrOpcode.FloatUnary:
						flags |= FLOAT_UNARY;
					default:
				}
				row = body.nextRow(row);
			}
		}
		needs.flags = flags;
		return needs.sealed();
	}
}

/**
 * Lazy lookup of a program's C native names, runtime native symbol aliases, and per-call runtime needs.
 */
class IrNativeLookup {
	public final cNativeNames:Map<String, Bool>;
	public final runtimeSymbols:Map<String, String>;
	public final givenNatives:Array<String>;
	public final generation:Int;
	final callNeeds:Map<String, IrRuntimeNeeds> = [];

	public function new(natives:Array<IrNative>, cNatives:Array<compiler.ir.Ir.IrCNative>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>) {
		cNativeNames = [for (native in cNatives) native.name => true];
		// A call reaches a runtime native by its symbol, whatever it was declared as (a std extern has its own name).
		runtimeSymbols = [
			for (native in natives)
				if (native.symbol != native.name)
				native.name => native.symbol
		];
		var bindings = [for (name => symbol in runtimeSymbols) name + "=" + symbol];
		std.Comparison.sort(bindings);
		givenNatives = [for (native in cNatives) native.name].concat(bindings);
		// The natives a call is read against, by generation: a function's needs are read again only when they change.
		generation = stageMemos == null ? -1 : stageMemos.runtimeNatives(givenNatives.join("\n"));
	}

	/** What a call of each name needs in this program, worked out once. */
	public function callOf(declared:String):IrRuntimeNeeds {
		var call = callNeeds.get(declared);
		if (call == null) {
			call = IrRuntimeNeeds.ofCall(cNativeNames.exists(declared),
				runtimeSymbols.get(declared) ?? declared);
			callNeeds.set(declared, call);
		}
		return call;
	}
}

/**
 * How many functions need each runtime feature (a bit of `IrRuntimeNeeds.flags`) and each string fast path, their calls
 * resolved. The runtime surface depends only on which are needed at all, so functions that change what they need leave it as it
 * is unless one adds the first user of a feature or takes away the last (`IrRuntimeSurface.finish`). Also the difference two
 * such counts make.
 */
class IrRuntimeNeedsTally {
	final features:Array<Int> = [for (_ in 0...32) 0];
	final fastPaths:Map<String, Int> = [];

	public function new() {}

	public function count(needs:IrRuntimeNeeds, by:Int):Void {
		var rest = needs.flags, bit = 0;
		while (rest != 0) {
			if (rest & 1 != 0)
				features[bit] += by;
			rest >>>= 1;
			bit++;
		}
		for (name in needs.fastPaths)
			fastPaths.set(name, (fastPaths.get(name) ?? 0) + by);
	}

	/** Whether the same features and fast paths are needed with `shift` added as without. */
	public function sameNeededWith(shift:IrRuntimeNeedsTally):Bool {
		for (bit in 0...features.length)
			if ((features[bit] > 0) != (features[bit] + shift.features[bit] > 0))
				return false;
		for (name => by in shift.fastPaths) {
			var held = fastPaths.get(name) ?? 0;
			if ((held > 0) != (held + by > 0))
				return false;
		}
		return true;
	}

	public function add(shift:IrRuntimeNeedsTally):Void {
		for (bit in 0...features.length)
			features[bit] += shift.features[bit];
		for (name => by in shift.fastPaths)
			fastPaths.set(name, (fastPaths.get(name) ?? 0) + by);
	}
}

/** Memoized whole-program runtime surface summary (`IrRuntimeSurface.NEEDS_STEP`). */
class IrRuntimeSurfaceSummary {
	public final flags:Int;
	public final fastPaths:Array<String>;
	public final cNativeFunctions:Array<String>;

	public function new(flags:Int, fastPaths:Array<String>, cNativeFunctions:Array<String>) {
		this.flags = flags;
		this.fastPaths = fastPaths;
		this.cNativeFunctions = cNativeFunctions;
	}
}
