package compiler.compilation;

import compiler.compilation.BuildRetries;
import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.QualifiedName;
import compiler.ir.Ir.IrObject;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.analysis.PreparedEdges;
import compiler.ir.gen.IrGenerator;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;
import compiler.semantic.SemanticSignature;
import compiler.semantic.UnitKind;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.LintFact;
import compiler.types.TypedAst.TypedProgram;
import std.time.Clock;

/**
 * Function publication and IR lowering phase of the frontend: one-shot and incremental
 * function-to-IR lowering, pending IR generation, per-unit reads/structures/digests/signatures
 * publication, closure object ownership, helper call checks, and typed-body release.
 */
class FrontendLoweringPhase {
	/**
	 * How many retyped functions a build lowers one by one, checking that the reachability edges still hold, before it walks the
	 * program instead. A line added to a file retypes every function below it, so this covers a large file.
	 */
	static inline final MAX_HELD_EDGE_UNITS = 1024;

	/**
	 * The IR of `fn`, whose body a build let go (`releaseTypedBodies`): the IR the database holds under its name, which that build
	 * made from the body. A helper a build takes as it is from the last build is published so, wherever it is published.
	 */
	static function releasedIr(generation:compiler.query.ComputedQueryKind<IrFunction>,
			fn:compiler.types.TypedAst.TypedFunction):IrFunction {
		var kept = generation.kept(IrSymbol.of(fn.name).id);
		if (kept == null)
			throw new InternalError('the released function ${fn.name} has no IR in the session');
		return kept;
	}

	/**
	 * Lets go of the typed bodies of the functions this build lowered (`FrontendBuild.releasedBodies`), in place, keeping what each
	 * body reached (`TypedFunction.releasedReaches`): nothing reads a typed body once its function has IR, which a build keeps
	 * until the function is typed again, and typing it again (an edit of its file, or a read that changed) makes a new body. A
	 * helper a later build takes as it is (`TypingSession.keptHelper`) is published with the IR the database holds for it, not
	 * generated again. A build that is not taken leaves the functions it typed unreachable.
	 */
	public static function releaseTypedBodies(build:FrontendBuild):Void {
		var context = build.context,
			session = context.session,
			recordLiveNeeds = session != null && context.livePatching && !context.isWasmTarget();
		if (context.keepsTypedBodies)
			return;
		var runtimeSymbols:Null<Map<String, String>> = null;
		if (recordLiveNeeds && build.releasedBodies.length > 0) {
			runtimeSymbols = [];
			for (native in build.irNatives)
				if (native.symbol != native.name)
					runtimeSymbols.set(native.name, native.symbol);
		}
		for (fn in build.releasedBodies) {
			if (recordLiveNeeds && session != null && fn.body != null && runtimeSymbols != null) {
				var fpMap:Map<String, Bool> = [],
					flags = compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds.scanTyped(fn, runtimeSymbols, fpMap);
				var fpList:Null<Array<String>> = null;
				for (name in fpMap.keys()) {
					if (fpList == null)
						fpList = [];
					fpList.push(name);
				}
				session.liveRuntimeNeeds.set(IrSymbol.of(fn.name).functionKey(), {flags: flags, fastPaths: fpList});
			}
			fn.releasedReaches = compiler.types.TypedAst.TypedReaches.ofFunction(fn);
			compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
		}
	}

	/** What the demand walk starts from besides the probes (`demandProbes`). */
	static function demandRoots(build:FrontendBuild):Array<String> {
		var context = build.context, entryPoint = build.semanticAssembly.entryPoint;
		var roots:Array<String> = entryPoint == null ? ["main", "Main.main"] : [entryPoint];
		for (name in context.exportedFunctions())
			roots.push(name);
		roots.push(compiler.core.StdlibNames.RUNTIME_ERROR_RAISE);
		if (context.isWasmTarget())
			roots.push(compiler.core.StdlibNames.WASM_STRINGS_INT_TO_STRING);
		else
			roots.push(compiler.core.StdlibNames.RUNTIME_ERROR_INSTALL);
		for (classDecl in build.typed().classes)
			roots.push(classDecl.name + ".__init__");
		return roots;
	}

	/** The static initializer probes and live initializers, with each probe's version by its global. */
	static function demandProbes(build:FrontendBuild, forSession:Bool):{
		probes:Array<IrFunction>,
		probeVersions:Map<String, Int>
	} {
		var typedNew = build.typed(),
			generator = build.generator;
		var probes:Array<IrFunction> = [],
			probeMap = new compiler.core.Symbol.SymbolMap<IrFunction>(),
			probeVersions:Map<String, Int> = [],
			settledLazy = forSession && compiler.semantic.SemanticAssembly.isSettledLazy(build.semanticAssembly);
		for (classDecl in typedNew.classes)
			for (field in classDecl.fields)
				if (field.isStatic && (field.isDynamicMethod == true || !field.isInline)
					&& compiler.types.TypedAst.TypedAstTools.hasInitializer(field)) {
					var global = classDecl.name + "." + field.name,
						probeName = compiler.ir.pipeline.IrProgramInitializers.PROBE + global,
						probe:IrFunction;
					if (forSession)
						probe = FrontendIrAssemblyPhase.bootFunction(build, probeName, [classDecl], [field],
							() -> compiler.ir.pipeline.IrProgramInitializers.staticInitializerProbe(generator,
							classDecl, field),
							settledLazy);
					else
						probe = compiler.ir.pipeline.IrProgramInitializers.staticInitializerProbe(generator, classDecl,
							field);
					probes.push(probe);
					if (field.isDynamicMethod != true)
						probeMap.set(compiler.core.Symbol.SymbolTable.intern(global), probe);
					probeVersions.set(global, probe.version);
				}
		if (!forSession)
			build.staticInitProbes = probeMap;
		for (liveInit in build.liveInitializers)
			probes.push(liveInit);
		return {probes: probes, probeVersions: probeVersions};
	}

	/**
	 * Whether this build may defer IR lowering via `IrDemandWalk`: only lowering builds with a concrete entry point
	 * that are not capturing compilation units (`--compile-unit` has `requireEntry == false`, and unit-saving builds
	 * must lower every library function eagerly so persisted `.hxcu` artifacts are complete).
	 */
	static inline function canDemandLower(build:FrontendBuild):Bool {
		var context = build.context;
		return build.lowerToIr && build.semanticAssembly.entryPoint != null
			&& context.savesUnitsAfterTables == null && !context.eagerUnitLowering;
	}

	/**
	 * One-shot lowering path (no session, `CompilationContext.session`; `!indexSemantics && !checkReuse && !reverseTypingOrder && !compiledOnce`):
	 * runs on-demand IR generation from the reachability walk (`IrDemandWalk`) so unreached functions are never lowered to IR,
	 * lowering each reached wave in parallel and releasing `TypedStatement` trees immediately. Falls back to eager lowering only
	 * when saving a compilation unit (`savesUnitsAfterTables != null`) or lowering without an entry point.
	 */
	public static function publishFunctionsOneShot(build:FrontendBuild):Void {
		var context = build.context,
			token = build.token,
			typedNew = build.typed(),
			generator = build.generator,
			invalidated = build.semanticAssembly.invalidated,
			functions = typedNew.functions,
			count = functions.length,
			threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		build.touchedModules = [];
		build.typedByName = new std.collections.HashMap();
		var generatedIr:Array<IrFunction> = [];
		if (canDemandLower(build)) {
			FrontendIrAssemblyPhase.prepareDemandTables(build);
			var readyIr = new compiler.core.Symbol.SymbolMap<IrFunction>(),
				deferredTyped = new compiler.core.Symbol.SymbolMap<compiler.types.TypedAst.TypedFunction>(),
				structurePrinters = FrontendIrAssemblyPhase.seedStructurePrinters(build, readyIr);
			for (fn in functions)
				deferredTyped.set(compiler.core.Symbol.SymbolTable.intern(fn.name), fn);
			var staticFields = compiler.ir.pipeline.IrProgramAssembler.staticFieldsFrom(generator, typedNew, []),
				rp = demandProbes(build, false),
				declaredMethods = context.livePatching && !context.isWasmTarget(),
				scratch = compiler.ir.analysis.IrEdges.scratch(),
				prepared = new PreparedEdges(),
				freeWorkers:Array<IrGenerator> = [],
				workersLock = new std.thread.Mutex();
			var walk = compiler.ir.gen.IrDemandWalk.run(generator, build.objects, build.interfaces, build.irNatives,
				build.irCNatives, staticFields, readyIr, deferredTyped, null, demandRoots(build), rp.probes,
				declaredMethods,
				null, wave -> {
					var waveCount = wave.length, out:Array<IrFunction> = [];
					if (threads > 1 && waveCount >= 64) {
						var slots:Array<Null<IrFunction>> = [],
							edges:Array<Null<compiler.ir.analysis.IrEdges>> = [];
						slots.resize(waveCount);
						edges.resize(waveCount);
						var waveWorkers:Array<IrGenerator> = [], order = largestFirst(wave);
						compiler.core.Parallel.forEachWith(waveCount, threads, () -> {
							workersLock.acquire();
							var worker = freeWorkers.pop();
							if (worker == null)
								worker = generator.workerClone();
							waveWorkers.push(worker);
							workersLock.release();
							return worker;
						}, (position, worker) -> {
							checkCancelled(token);
							var index = order[position], fn = wave[index];
							var ir = worker.generateFunction(fn);
							slots[index] = ir;
							// The function keeps its symbol, which the walk looks it up by: interned here, not on the main thread.
							ir.symbol;
							// The walk follows every function of the wave next.
							edges[index] = worker.edgesOf(ir);
							compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
						}, 2);
						for (worker in waveWorkers)
							freeWorkers.push(worker);
						for (i in 0...waveCount) {
							var ir = slots[i], read = edges[i];
							if (ir != null) {
								out.push(ir);
								if (read != null)
									prepared.put(ir, read);
							}
						}
					} else {
						for (fn in wave) {
							checkCancelled(token);
							out.push(generator.generateFunction(fn));
							compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
						}
					}
					return out;
				}, ir -> prepared.take(ir) ?? compiler.ir.analysis.IrEdges.ofTypes(ir, scratch));
			for (worker in freeWorkers)
				worker.releaseScratch();
			if (structurePrinters != null)
				for (symId in structurePrinters.keys()) {
					walk.reached.remove(symId);
					walk.stubSet.remove(symId);
					walk.skippedIds.remove(symId);
				}
			for (symId in walk.reached.keys()) {
				var ir = readyIr.get(symId);
				if (ir != null)
					generatedIr.push(ir);
			}
			for (stub in walk.stubs)
				if (structurePrinters == null || !structurePrinters.exists(stub.symbol.symbolId()))
					generatedIr.push(stub);
			if (declaredMethods) {
				var runtimeSymbols:Map<String, String> = [
					for (native in build.irNatives)
						if (native.symbol != native.name) native.name => native.symbol
				];
				var fpMap:Map<String, Bool> = [], flags = 0;
				for (symId => fn in deferredTyped)
					if (!walk.reached.exists(symId))
						flags |= compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds.scanTyped(fn, runtimeSymbols,
							fpMap);
				build.unreachedRuntimeFlags = flags;
				build.unreachedFastPaths = [for (fp in fpMap.keys()) fp];
				std.Comparison.sort(build.unreachedFastPaths);
			}
			for (fn in functions)
				compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
			build.demandLowered = walk.loweredCount;
			build.demandSkipped = walk.skippedCount;
			build.demandSkippedIds = walk.skippedIds;
			context.state.lastBuild.demandLowered = build.demandLowered;
			context.state.lastBuild.demandSkipped = build.demandSkipped;
		} else if (threads > 1 && count >= 64) {
			var slots:Array<Null<IrFunction>> = [];
			slots.resize(count);
			var workers:Array<IrGenerator> = [],
				workersLock = new std.thread.Mutex();
			compiler.core.Parallel.forEachWith(count, threads, () -> {
				var worker = generator.workerClone();
				workersLock.acquire();
				workers.push(worker);
				workersLock.release();
				return worker;
			}, (index, worker) -> {
				checkCancelled(token);
				var fn = functions[index];
				slots[index] = worker.generateFunction(fn);
				compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
			}, 16);
			for (worker in workers)
				worker.releaseScratch();
			for (i in 0...count) {
				var ir = slots[i];
				if (ir != null)
					generatedIr.push(ir);
			}
		} else {
			for (pos in 0...count) {
				checkCancelled(token);
				var fn = functions[pos];
				generatedIr.push(generator.generateFunction(fn));
				compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
			}
		}
		var retyped = build.retyped;
		// A one-shot build keeps nothing: a shared helper, made for no function (`HelperRequests.subjectOrigin`), was typed now.
		for (fn in functions) {
			var origin = fn.origin;
			if (invalidated.exists(fn.name) || (origin != null && invalidated.exists(origin))
				|| compiler.types.typing.HelperRequests.originSubject(origin) != null)
				retyped.push(fn.name);
		}
		generatedIr.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		var hasDuplicate = false;
		for (i in 1...generatedIr.length)
			if (generatedIr[i].name == generatedIr[i - 1].name) {
				hasDuplicate = true;
				break;
			}
		var uniqueIr = generatedIr;
		if (hasDuplicate) {
			uniqueIr = [];
			for (ir in generatedIr) {
				if (uniqueIr.length > 0 && uniqueIr[uniqueIr.length - 1].name == ir.name)
					uniqueIr[uniqueIr.length - 1] = ir;
				else
					uniqueIr.push(ir);
			}
		}
		build.cached = uniqueIr;
		build.cachedNames = [for (ir in uniqueIr) ir.name];
		build.retyped = FrontendCompilation.uniqueSorted(retyped);
		build.regenerated = build.cachedNames.copy();
		FrontendIrAssemblyPhase.dropUnusedKeyPathFields(typedNew, build.cached);
		// Nothing reads typing reads, signatures, or per-unit records past lowering on a one-shot build.
		build.reads = null;
		build.inferredSignatures = [];
		build.typedUnits = [];
		build.anonymousUnits = [];
		var doneSample = AllocationMeter.sample();
		build.allocationAfterFunctions = doneSample;
		build.allocationAfterIndexPublication = doneSample;
		build.allocationBeforeModulePrune = doneSample;
		build.allocationAfterModulePrune = doneSample;
		build.allocationAfterPrune = doneSample;
		build.irGenerationDoneAt = now();
	}

	/**
	 * The indices of `functions`, those of the largest bodies first: a wave ends when its last function is lowered, so a large one
	 * taken last leaves every other thread waiting for it.
	 */
	static function largestFirst(functions:Array<compiler.types.TypedAst.TypedFunction>):Array<Int> {
		var sizes = [for (fn in functions) {
			var body = fn.body;
			body == null ? 0 : body.exprCount;
		}],
			order = [for (index in 0...functions.length) index];
		order.sort((left, right) -> sizes[left] != sizes[right] ? sizes[right] - sizes[left] : left - right);
		return order;
	}

	/**
	 * A build that lowers every function cannot publish one that only a demand build could leave as it is: restored without its
	 * body, deferred, and with no IR in the session, as a store or a compilation unit holds what its program did not reach. The
	 * build may follow any such build: one that saves units (`eagerUnitLowering`, `savesUnitsAfterTables`) or has no entry. When
	 * one is found, every deferred function without IR is typed again (`DemandBodiesNeeded`), those that still have their bodies
	 * too: a helper typed again is made only when a function asking for it is typed, and each asking for it is one of these.
	 */
	static function requireDeferredBodies(build:FrontendBuild):Void {
		var context = build.context,
			owners = build.semanticAssembly.owners,
			generation = context.state.irGeneration,
			missing:Array<{module:String, name:String}> = [],
			withoutBody = false;
		for (module in build.names) {
			var state = context.state.modules.get(module);
			if (state == null || !state.units.anyDeferred())
				continue;
			for (name => unit in state.units.all) {
				var held = unit.typed;
				if (!unit.irDeferred || unit.ir != null || held == null)
					continue;
				var owner = owners.get(name), typed = build.typedByName.get(name);
				// One this build typed again has its new body.
				if ((owner != null && owner != module)
					|| (typed != null && typed != held && typed.releasedReaches == null)
					|| generation.kept(IrSymbol.of(name).id) != null)
					continue;
				if (held.releasedReaches != null)
					withoutBody = true;
				// A dispatch entry or a lambda is typed again with the function it is made with.
				var needed:Null<String> = name, holder = module;
				while (needed != null) {
					holder = owners.get(needed) ?? holder;
					missing.push({module: holder, name: needed});
					needed = madeWith(context.state.modules.get(holder), needed);
				}
			}
		}
		if (withoutBody)
			throw new BuildRetries.DemandBodiesNeeded(missing);
	}

	/**
	 * Each typed function into its module's state, with the dependencies and queries typing recorded for it, and lowered to IR
	 * when the build lowers.
	 */
	public static function publishFunctions(build:FrontendBuild):Void {
		var context = build.context,
			token = build.token,
			rollbackModules = build.rollbackModules,
			typedNew = build.typed(),
			generator = build.generator,
			owners = build.semanticAssembly.owners,
			generatedByModule = build.semanticAssembly.generatedByModule,
			invalidated = build.semanticAssembly.invalidated,
			openedStructures = build.openedStructures,
			enumSpecializations = build.enumSpecializations,
			retyped = build.retyped,
			regenerated = build.regenerated,
			indexSemantics = build.indexSemantics,
			lowerToIr = build.lowerToIr,
			canDemandLower = canDemandLower(build),
			generation = context.state.irGeneration,
			releasesBodies = context.session != null && !indexSemantics,
			keepsLintFacts = context.session != null,
			lintUnits = build.lintUnits,
			indexedBodies = context.indexedBodyModules;
		var touchedModules:Map<String, Bool> = [],
			typedByName = new std.collections.HashMap<String, compiler.types.TypedAst.TypedFunction>(),
			ownedGeneratedModules:Map<String, Bool> = [],
			queries = context.state.queries,
			lowering = context.state.loweringFacts,
			loweringFactsChanged = build.loweringFactsChanged,
			closureObjects = build.closureObjects ?? [],
			modules = context.state.modules,
			typedUnits = build.typedUnits,
			hasInvalidated = !Maps.isEmpty(invalidated);
		build.closureObjects = null;
		build.touchedModules = touchedModules;
		build.typedByName = typedByName;
		typedByName.reserve(typedNew.functions.length);
		for (fn in typedNew.functions)
			typedByName.set(fn.name, fn);
		if (lowerToIr && !canDemandLower)
			requireDeferredBodies(build);
		// Reversed with the typing order (`--reverse-typing-order`): what a function lowers to must not depend on the functions
		// lowered before it (ADR 0036).
		var publishOrder = typedNew.functions;
		if (context.options.reverseTypingOrder) {
			publishOrder = publishOrder.copy();
			publishOrder.reverse();
		}
		var preGenerated:Null<Array<Null<IrFunction>>> = null,
			preReads:Null<Array<Null<compiler.ir.gen.IrGenerator.LoweringReads>>> = null,
			threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		if (lowerToIr && !canDemandLower && threads > 1 && publishOrder.length >= 512) {
			var pending:Array<Int> = [];
			for (pos in 0...publishOrder.length) {
				var fn = publishOrder[pos];
				if (fn.releasedReaches != null)
					continue;
				var module = resolveFunctionModule(build, fn, owners, typedByName, null, typedNew.classes),
					current = modules.get(module),
					unit = current == null ? null : current.units.get(fn.name);
				if (unit != null && unit.typed == fn && !unit.irPending && unit.ir != null)
					continue;
				pending.push(pos);
			}
			if (pending.length >= 512) {
				var generatedIr:Array<Null<IrFunction>> = [],
					generatedReads:Array<Null<compiler.ir.gen.IrGenerator.LoweringReads>> = [];
				generatedIr.resize(publishOrder.length);
				generatedReads.resize(publishOrder.length);
				var workers:Array<IrGenerator> = [],
					workersLock = new std.thread.Mutex();
				compiler.core.Parallel.forEachWith(pending.length, threads, () -> {
					var worker = generator.workerClone();
					workersLock.acquire();
					workers.push(worker);
					workersLock.release();
					return worker;
				}, (index, worker) -> {
					checkCancelled(token);
					var pos = pending[index];
					generatedIr[pos] = worker.generateFunction(publishOrder[pos]);
					generatedReads[pos] = worker.takeReads();
				}, 16);
				for (worker in workers)
					worker.releaseScratch();
				preGenerated = generatedIr;
				preReads = generatedReads;
			}
		}
		for (pos in 0...publishOrder.length) {
			var fn = publishOrder[pos];
			checkCancelled(token);
			checkLambdaOrigin(fn);
			var owner = build.ownerOf(fn.name),
				// One made for another function can have an owner already: a lazy restart claims all a module was stored with. Made again, it
				// is noted as generated all the same, or the prune, which finds its name nowhere in the module's source, drops it.
				generated = fn.origin != null || owner == null,
				module = owner != null ? owner : resolveFunctionModule(build, fn, owners, typedByName, null,
					typedNew.classes);
			if (generated) {
				var generatedNames = generatedByModule.get(module);
				if (generatedNames == null || !generatedNames.exists(fn.name)) {
					if (generatedNames == null) {
						generatedNames = [];
						generatedByModule.set(module, generatedNames);
						ownedGeneratedModules.set(module, true);
					} else if (!ownedGeneratedModules.exists(module)) {
						generatedNames = generatedNames.copy();
						generatedByModule.set(module, generatedNames);
						ownedGeneratedModules.set(module, true);
					}
					generatedNames.set(fn.name, true);
				}
			}
			var current = modules.get(module),
				unit = current == null ? null : current.units.get(fn.name),
				semanticOrigin = fn.origin;
			var reindexedModule = indexSemantics && build.reindexedModules.exists(module);
			if (current != null && unit != null && unit.typed == fn && unit.typedAt == current.revision
				&& (!lowerToIr || (!unit.irPending && (unit.ir != null || (canDemandLower && unit.irDeferred))
				&& !loweringFactsChanged))
				&& !typedUnits.exists(fn.name)
				&& (semanticOrigin == null || !typedUnits.exists(semanticOrigin))
				&& !(reindexedModule && current.semanticModel != null && !defaultCopy(build, fn))
				&& (!hasInvalidated || (!invalidated.exists(fn.name)
				&& (semanticOrigin == null || !invalidated.exists(semanticOrigin)))))
				continue;
			var wasTyped = unit == null || unit.typed != fn || typedUnits.exists(fn.name)
				|| (semanticOrigin != null && typedUnits.exists(semanticOrigin)),
				openedRecord = wasTyped ? openedStructures.get(fn.name) : (unit == null ? null : unit.openedStructures),
				// Kept while the function waits for its IR (`!lowerToIr` or on-demand deferred): lowered, its IR names them.
				enumRecord = (lowerToIr && !canDemandLower) ? null : wasTyped ? enumSpecializations.get(fn.name)
					: (unit == null ? null : unit.enumSpecializations),
				// IR made over a lowering fact that changed since (a shape's openness, a type's owner) is made again, though its
				// function is the same.
				heldIr = unit == null || unit.irPending ? null : unit.ir,
				factsChanged = loweringFactsChanged && heldIr != null
					&& lowering.staleIr(queries, generation, heldIr.symbol.id, heldIr),
				semanticallyInvalidated = hasInvalidated && (invalidated.exists(fn.name)
					|| (semanticOrigin != null && invalidated.exists(semanticOrigin)));
			if (semanticallyInvalidated)
				retyped.push(fn.name);
			// A function kept as the last build made it, already published at this module's current revision with its IR
			// and key paths unchanged, needs no copy of the module state.
			if (current != null && unit != null && unit.typed == fn && unit.typedAt == current.revision
				&& unit.openedStructures == openedRecord
				&& unit.enumSpecializations == enumRecord && !factsChanged
				&& !(reindexedModule && current.semanticModel != null && !defaultCopy(build, fn))
				&& (lowerToIr ? (!unit.irPending && (unit.ir != null || (canDemandLower && unit.irDeferred)))
				: !wasTyped))
				continue;
			touchedModules.set(module, true);
			var state = context.state.writableState(module, rollbackModules),
				held = state.units.typed(fn.name);
			if (held != fn && sharedHelper(fn))
				build.newlyTypedHelpers.set(fn.name, true);
			state.units.setTyped(fn.name, fn, state.revision, openedRecord, enumRecord);
			// A function the database holds without its body (`releasedReaches`) keeps the facts it was typed with.
			if (keepsLintFacts && wasTyped && fn.releasedReaches == null)
				state.units.setLintFacts(fn.name, lintUnits.get(fn.name));
			// A function kept as the last build made it keeps the objects it made then.
			if (held != fn)
				keepMadeObjects(state, fn.name, objectsMadeBy(fn, closureObjects));
			var model = state.semanticModel;
			// What stands for a body that failed is indexed as far as it types (`FailedBodies.publishPartial`).
			var standsIn = build.failure != null && build.failure.standIns.exists(fn.name);
			if (indexSemantics && model != null && !standsIn && !defaultCopy(build, fn)) {
				if (indexedBodies == null || indexedBodies.exists(module)) {
					model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
						context.state.semanticWorkspace.resolveEnumCaseId, token);
					state.removeUnindexedBody(fn.name);
				} else {
					model.index.indexTypedSignature(fn, context.state.semanticWorkspace.resolveSymbolId);
					if (context.session != null)
						context.session.moduleRecord(state).markUnindexedBody(fn.name);
				}
			}
			if (lowerToIr) {
				var previous = state.units.irPending(fn.name) ? null : state.units.ir(fn.name);
				// Typed to the very function the module holds (a helper kept as the last build made it): its IR is the one it has.
				if (held == fn && previous != null && !factsChanged)
					continue;
				if (canDemandLower && fn.releasedReaches == null) {
					// Defer IR generation until `generateDemandIr` runs the reachability walk after pruning.
					if (previous == null && generated)
						previous = generation.kept(IrSymbol.of(fn.name).id);
					if (previous != null)
						build.demandPreviousIr.set(fn.name, previous);
					state.units.setIr(fn.name, null);
					state.units.setIrDeferred(fn.name, true);
					state.units.setIrPending(fn.name, false);
					build.demandChangedUnits.push({
						module: module,
						fn: fn,
						previous: previous,
						generated: generated
					});
					continue;
				}
				if (canDemandLower && fn.releasedReaches != null
					&& generation.kept(IrSymbol.of(fn.name).id) == null) {
					state.units.setIr(fn.name, null);
					state.units.setIrDeferred(fn.name, true);
					state.units.setIrPending(fn.name, false);
					continue;
				}
				var pre = preGenerated == null ? null : preGenerated[pos],
					reads:Null<Array<Int>> = null,
					ir:IrFunction;
				if (pre != null && preReads != null) {
					ir = pre;
					reads = lowering.readsOf(queries, preReads[pos], generator.facts);
				} else if (fn.releasedReaches == null) {
					generator.takeReads();
					ir = generator.generateFunction(fn);
					reads = lowering.readsOf(queries, generator.takeReads(), generator.facts);
				} else {
					// Kept as the database holds it, with what it read.
					ir = releasedIr(generation, fn);
				}
				var key = ir.symbol.id,
					kept = generation.kept(key);
				if (releasesBodies && fn.releasedReaches == null)
					build.releasedBodies.push(fn);
				// A generated function can move to another module (a specialization goes with the code that asked for it first,
				// a shared helper with its subject's declaration): the IR it had is the database's, under its name.
				if (previous == null && generated)
					previous = kept;
				state.units.setIrPending(fn.name, false);
				// What the session keeps of the IR it had is its body alone: the new IR is compared as rows, encoded, and keeps that
				// encoding as its body, which the encode point then takes as it is.
				if (kept != null)
					ir.encodedBody();
				// Typed again to the IR it already had (a helper every build types from the program's requests, an edit that changes
				// nothing the function compiles to): the function keeps that IR, so nothing after it sees a change.
				var made = generation.put(queries, key, ir, reads);
				state.units.setIr(fn.name, made);
				keepIrFacts(context, made);
				if (made != previous) {
					regenerated.push(fn.name);
					if (!semanticallyInvalidated && sharedHelper(fn) && (previous != null || held != fn))
						retyped.push(fn.name);
				}
			} else
				state.units.setIrPending(fn.name, true);
		}
		if (context.options.checkReuse)
			checkClosureObjectsOwned(typedNew.functions, closureObjects);
		publishUnitReads(build);
		publishStructures(build);
		publishOpenedStructures(build);
		publishLintFacts(build);
		// What a next build decides what to redo by: a compile that keeps no session has no next build.
		var scope = context.session;
		if (scope != null) {
			publishDeclarationTypeDigests(build, scope);
			publishInferredSignatures(build, scope);
		}
		publishTypedBodies(build);
		build.allocationAfterFunctions = AllocationMeter.sample();
	}

	/**
	 * Keeps with their modules the lint facts of the units `publishFunctions` does not visit, in a build that keeps a session: a
	 * field initializer's, and a body's checked alone (`TypingSession.keepChecked`). A unit typed again gives its own, and one
	 * whose declaration is gone takes its own with it, as a function the prune removes does (`ModuleUnits.removeFunction`).
	 */
	static function publishLintFacts(build:FrontendBuild):Void {
		var context = build.context, recorded = build.lintUnits;
		build.lintUnits = [];
		if (context.session == null)
			return;
		var owners = build.semanticAssembly.owners,
			defaultUnits = build.semanticAssembly.defaultUnits,
			typedByName = build.typedByName;
		function publish(unit:String, facts:Null<Array<LintFact>>):Void {
			if (typedByName.exists(unit))
				return;
			var module = unitModule(build, unit, owners) ?? defaultUnits.get(unit),
				state = module == null ? null : context.state.modules.get(module);
			if (module == null || state == null)
				return;
			var held = state.units.get(unit);
			if (sameLintFacts(held == null ? null : held.lintFacts, facts))
				return;
			context.state.writableState(module, build.rollbackModules).units.setLintFacts(unit, facts);
		}
		for (unit => facts in recorded)
			publish(unit, facts);
		for (unit in build.typedUnits.keys())
			if (!recorded.exists(unit))
				publish(unit, null);
		for (name in build.names) {
			var state = context.state.modules.get(name);
			// A module not parsed again since its last good build declares what it did.
			if (state == null || !state.units.anyLintFacts() || (state.ast == null
				&& state.lastGoodRevision == state.revision))
				continue;
			final moduleState = state;
			var gone:Array<String> = [];
			moduleState.units.forEachLintFacts((unit, held) -> if (held.typed == null && !defaultUnits.exists(unit)
				&& !ModuleStructures.declared(moduleState, unit, owners)) gone.push(unit));
			if (gone.length > 0) {
				var writable = context.state.writableState(name, build.rollbackModules);
				for (unit in gone)
					writable.units.setLintFacts(unit, null);
			}
		}
	}

	static function sameLintFacts(left:Null<Array<LintFact>>,
			right:Null<Array<LintFact>>):Bool {
		if (left == right)
			return true;
		if (left == null || right == null)
			return false;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (!sameLintFact(left[index], right[index]))
				return false;
		return true;
	}

	static function sameLintFact(left:LintFact, right:LintFact):Bool
		return switch [left, right] {
			case [Unbound(a), Unbound(b)]: a.name == b.name && a.what == b.what && sameSpan(a.span, b.span);
			case [NonExceptionThrown(a), NonExceptionThrown(b)]: a.thrown == b.thrown && sameSpan(a.span, b.span);
			case [TrailingValue(a), TrailingValue(b)]: a.arrowAgrees == b.arrowAgrees && sameSpan(a.span, b.span);
			case [TypedefMutated(a), TypedefMutated(b)]:
				a.typeName == b.typeName && a.field == b.field && sameSpan(a.span, b.span);
			case [ResultDiscarded(a), ResultDiscarded(b)]:
				a.typeName == b.typeName && sameSpan(a.span, b.span);
			case [DisposableUnclosed(a), DisposableUnclosed(b)]:
				a.name == b.name && a.typeName == b.typeName && sameSpan(a.span, b.span);
			case [MutexWithoutDefer(a), MutexWithoutDefer(b)]:
				a.receiver == b.receiver && sameSpan(a.span, b.span);
			default: false;
		};

	/** The same place in the same text: a span of an older text of the file is another place, which the module must take. */
	static function sameSpan(left:compiler.core.Source.SourceSpan, right:compiler.core.Source.SourceSpan):Bool
		return left.start == right.start && left.end == right.end && left.file == right.file;

	/**
	 * Records opened structures for non-function typing units (such as field initializers) that `publishFunctions` does not visit.
	 */
	static function publishOpenedStructures(build:FrontendBuild):Void {
		var context = build.context;
		if (context.session == null)
			return;
		var owners = build.semanticAssembly.owners,
			opened = build.openedStructures;
		for (unit => shapes in opened) {
			if (build.typedByName.exists(unit))
				continue;
			var module = unitModule(build, unit, owners),
				state = module == null ? null : context.state.modules.get(module);
			if (module == null || state == null)
				continue;
			context.state.writableState(module, build.rollbackModules).units.setOpenedStructures(unit, shapes);
		}
		for (unit in build.typedUnits.keys()) {
			if (build.typedByName.exists(unit) || opened.exists(unit))
				continue;
			var module = unitModule(build, unit, owners),
				state = module == null ? null : context.state.modules.get(module);
			if (module == null || state == null)
				continue;
			var existing = state.units.get(unit);
			if (existing != null && existing.openedStructures != null)
				context.state.writableState(module, build.rollbackModules).units.setOpenedStructures(unit, null);
		}
	}

	/**
	 * The function whose typing makes `name`, held by `state`: a method's dispatch entry (`DefaultArguments`), a lambda or an adapter
	 * is no unit of its own, so typing it again is typing that function again. Null for a function typed by itself.
	 */
	static function madeWith(state:Null<ModuleState>, name:String):Null<String> {
		var fn = state == null ? null : state.units.typed(name);
		return fn == null || compiler.semantic.UnitKind.of(name) != Made || ModuleFunctionEdges.shared(fn)
			|| fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization || fn.origin == name
			? null : fn.origin;
	}

	/** Lowers reached functions on demand (`IrDemandWalk`), or all pending IR when saving a compilation unit. */
	public static function generatePendingIr(build:FrontendBuild):Void {
		var context = build.context;
		if (canDemandLower(build)) {
			generateDemandIr(build);
			// It adds the helpers it found changed.
			build.retyped = FrontendCompilation.uniqueSorted(build.retyped);
			return;
		}
		var modules = context.state.modules,
			generator = build.generator,
			regenerated = build.regenerated;
		if (build.lowerToIr) {
			var pendingEntries:Array<{module:String, functionName:String,
				fn:compiler.types.TypedAst.TypedFunction}> = [];
			for (name in build.names) {
				var state = modules.get(name);
				if (state == null)
					continue;
				if (state.units.anyPending()) {
					var pending = state.units.pendingNames();
					for (functionName in pending) {
						var fn = state.units.typed(functionName);
						if (fn == null) {
							// An in-memory pending unit (`typedAt != 0`) must always have its typed function.
							if (state.units.typedAt(functionName) != 0)
								throw new InternalError('Pending IR function "$functionName" has no typed function');
							// A check-only unit restored from `.haxeon/queries` (`irPending == true, typed == null`) that
							// was not demanded by this lowering build is cleared so subsequent builds can settle/stay lazy
							// while still typing the unit if later demanded.
							var writable = context.state.writableState(name, build.rollbackModules);
							writable.units.setIrPending(functionName, false);
							writable.units.setTypedBody(functionName, false);
							continue;
						}
						pendingEntries.push({module: name, functionName: functionName, fn: fn});
					}
				}
				if (state.units.anyDeferred()) {
					for (functionName => unit in state.units.all) {
						if (!unit.irDeferred || unit.ir != null || unit.irPending)
							continue;
						var fn = unit.typed;
						if (fn != null && fn.releasedReaches == null)
							pendingEntries.push({module: name, functionName: functionName, fn: fn});
					}
				}
			}
			var preGenerated:Null<Array<Null<IrFunction>>> = null,
				preReads:Null<Array<Null<compiler.ir.gen.IrGenerator.LoweringReads>>> = null,
				threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
			if (threads > 1 && pendingEntries.length >= 512) {
				var generatedIr:Array<Null<IrFunction>> = [],
					generatedReads:Array<Null<compiler.ir.gen.IrGenerator.LoweringReads>> = [];
				generatedIr.resize(pendingEntries.length);
				generatedReads.resize(pendingEntries.length);
				var workers:Array<IrGenerator> = [],
					workersLock = new std.thread.Mutex();
				compiler.core.Parallel.forEachWith(pendingEntries.length, threads, () -> {
					var worker = generator.workerClone();
					workersLock.acquire();
					workers.push(worker);
					workersLock.release();
					return worker;
				}, (index, worker) -> {
					checkCancelled(build.token);
					generatedIr[index] = worker.generateFunction(pendingEntries[index].fn);
					generatedReads[index] = worker.takeReads();
				}, 16);
				for (worker in workers)
					worker.releaseScratch();
				preGenerated = generatedIr;
				preReads = generatedReads;
			}
			var currentModule:Null<String> = null,
				currentState:Null<ModuleState> = null;
			for (index in 0...pendingEntries.length) {
				checkCancelled(build.token);
				var entry = pendingEntries[index];
				var existing = currentState;
				var state:ModuleState;
				if (entry.module == currentModule && existing != null) {
					state = existing;
				} else {
					currentModule = entry.module;
					state = context.state.writableState(currentModule, build.rollbackModules);
					currentState = state;
				}
				var pre = preGenerated == null ? null : preGenerated[index],
					loweringReads:Null<compiler.ir.gen.IrGenerator.LoweringReads>,
					ir:IrFunction;
				if (pre != null && preReads != null) {
					ir = pre;
					loweringReads = preReads[index];
				} else {
					generator.takeReads();
					ir = generator.generateFunction(entry.fn);
					loweringReads = generator.takeReads();
				}
				var queries = context.state.queries;
				ir = context.state.irGeneration.put(queries, ir.symbol.id, ir,
					context.state.loweringFacts.readsOf(queries, loweringReads, generator.facts));
				state.units.setIr(entry.functionName, ir);
				keepIrFacts(context, ir);
				if (state.units.typedAt(entry.functionName) == 0)
					throw new InternalError('Pending IR function "${entry.functionName}" has no typed source revision');
				state.units.setIrPending(entry.functionName, false);
				regenerated.push(entry.functionName);
			}
		}
		build.regenerated = FrontendCompilation.uniqueSorted(regenerated);
		build.irGenerationDoneAt = now();
	}

	/**
	 * Session-mode on-demand IR generation (`IrDemandWalk`): lowers only functions reached by the reachability walk from the
	 * build's roots, keeping unreached functions deferred (`irDeferred = true`) with their `TypedBody` intact for zero-retype
	 * lowering if a later edit reaches them.
	 *
	 * Fast paths:
	 * - Settled lazy restart (`SemanticAssembly.isSettledLazy`): skips walking completely (0 decoded bodies).
	 * - Warm body edit (`SessionScope.demandIrSnapshot`): lowers only the retyped already-reached function(s) and checks
	 *   `IrEdgeGivers.hold`, reusing the reached set and stubs in O(changed) without touching unchanged functions.
	 */
	static function generateDemandIr(build:FrontendBuild):Void {
		var context = build.context,
			modules = context.state.modules,
			generator = build.generator,
			queries = context.state.queries,
			generation = context.state.irGeneration,
			lowering = context.state.loweringFacts,
			session = context.session,
			stageMemos = session == null ? null : session.stageMemos,
			demandEdges = session == null ? null : session.demandEdges,
			releasesBodies = session != null && !build.indexSemantics,
			regenerated = build.regenerated,
			checkReuse = context.options.checkReuse;
		var hasDeferred = false;
		for (name in build.names) {
			var state = modules.get(name);
			if (state != null && state.units.anyDeferred()) {
				hasDeferred = true;
				break;
			}
		}
		if (!hasDeferred && compiler.semantic.SemanticAssembly.isSettledLazy(build.semanticAssembly)) {
			build.demandReached = null;
			build.demandStubs = [];
			build.demandLowered = 0;
			build.demandSkipped = 0;
			context.state.lastBuild.demandLowered = 0;
			context.state.lastBuild.demandSkipped = 0;
			build.regenerated = FrontendCompilation.uniqueSorted(regenerated);
			build.irGenerationDoneAt = now();
			return;
		}
		FrontendIrAssemblyPhase.prepareDemandTables(build);
		var typedNew = build.typed(),
			declaredMethods = context.livePatching && !context.isWasmTarget(),
			staticFields = compiler.ir.pipeline.IrProgramAssembler.staticFieldsFrom(generator, typedNew, []),
			rp = demandProbes(build, true),
			liveRuntimeSymbols:Null<Map<String, String>> = declaredMethods ? [
				for (native in build.irNatives)
					if (native.symbol != native.name) native.name => native.symbol
			] : null;

		inline function commitLowered(module:String, fn:compiler.types.TypedAst.TypedFunction, ir:IrFunction,
				rawReads:Null<compiler.ir.gen.IrGenerator.LoweringReads>, previous:Null<IrFunction>,
				generated:Bool):IrFunction {
			var key = ir.symbol.id,
				kept = generation.kept(key),
				reads = lowering.readsOf(queries, rawReads, generator.facts);
			var liveSession = session, liveSyms = liveRuntimeSymbols;
			if (declaredMethods && liveSession != null && fn.body != null && liveSyms != null) {
				var fpMap:Map<String, Bool> = [],
					flags = compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds.scanTyped(fn, liveSyms,
						fpMap);
				var fpList:Null<Array<String>> = null;
				for (name in fpMap.keys()) {
					if (fpList == null)
						fpList = [];
					fpList.push(name);
				}
				liveSession.liveRuntimeNeeds.set(ir.symbol.functionKey(), {flags: flags, fastPaths: fpList});
			}
			if (releasesBodies && fn.releasedReaches == null)
				build.releasedBodies.push(fn);
			if (previous == null && generated)
				previous = kept;
			if (kept != null)
				ir.encodedBody();
			var made = generation.put(queries, key, ir, reads);
			var state = context.state.writableState(module, build.rollbackModules);
			state.units.setIrPending(fn.name, false);
			state.units.setIr(fn.name, made);
			keepIrFacts(context, made);
			if (made != previous) {
				regenerated.push(fn.name);
				// An invalidated one was counted as it was published.
				if (sharedHelper(fn) && !build.semanticAssembly.invalidated.exists(fn.name)
					&& (previous != null || build.newlyTypedHelpers.exists(fn.name)))
					build.retyped.push(fn.name);
			}
			return made;
		}

		// Warm body-edit fast path: if tables match and only already-reached functions were retyped without changing retention
		// or provider rows, lower only those changed functions and check `IrEdgeGivers.hold`.
		var fastLowered = 0,
			hadPending = false;
		for (name in build.names) {
			var state = modules.get(name);
			if (state != null && state.units.anyPending()) {
				hadPending = true;
				break;
			}
		}
		var snapshot = !checkReuse && session != null ? session.demandIrSnapshot : null;
		if (snapshot != null && !build.demandPrunedAny && !hadPending && !build.loweringFactsChanged
			&& build.liveInitializers.length == 0 && build.demandChangedUnits.length <= MAX_HELD_EDGE_UNITS
			&& snapshot.tablesMatch(build.semanticAssembly.entryPoint, context.exportedFunctions(), declaredMethods,
			context.isWasmTarget(), build.objects, build.interfaces, build.irNatives, build.irCNatives,
			staticFields, rp.probeVersions)) {
			var canFast = true, lowered:Array<compiler.compilation.FrontendCompilation.DemandChangedUnit> = [];
			for (entry in build.demandChangedUnits) {
				var symId = compiler.core.Symbol.SymbolTable.intern(entry.fn.name),
					prev = entry.previous;
				// One the walk left out whole, which is no root, stays deferred: no reached function calls what it did not call.
				if (prev == null && !declaredMethods && snapshot.skippedIds.exists(symId)
					&& !snapshot.stubSet.exists(symId)
					&& entry.fn.isExposed != true && entry.fn.isKept != true
					&& generator.providerRowOf(entry.fn) == null)
					continue;
				if (prev == null || !snapshot.reached.exists(symId)) {
					canFast = false;
					break;
				}
				lowered.push(entry);
				var newRet:compiler.ir.IrFunction.IrRetention = entry.fn.isExposed == true ? Expose
					: entry.fn.isKept == true ? Keep : Reachable;
				if (newRet != prev.retention || !sameProviderRow(generator.providerRowOf(entry.fn), prev.provides)) {
					canFast = false;
					break;
				}
			}
			if (canFast) {
				var edgesHeld = true;
				for (entry in lowered) {
					checkCancelled(build.token);
					generator.takeReads();
					var ir = generator.generateFunction(entry.fn),
						rawReads = generator.takeReads(),
						made = commitLowered(entry.module, entry.fn, ir, rawReads, entry.previous, entry.generated);
					fastLowered++;
					if (edgesHeld) {
						var prev = entry.previous;
						if (prev == null || (prev.retention != Reachable
							&& !compiler.ir.reuse.IrWalkTables.sameSignature(prev, made))) {
							edgesHeld = false;
						} else {
							var edges = demandEdges,
								prevEdges = edges != null
									? edges.made(prev, fn -> compiler.ir.analysis.IrEdges.ofTypes(fn))
									: compiler.ir.analysis.IrEdges.ofTypes(prev),
								newEdges = edges != null
									? edges.made(made, fn -> compiler.ir.analysis.IrEdges.ofTypes(fn))
									: compiler.ir.analysis.IrEdges.ofTypes(made);
							if (!snapshot.edgesHold(prevEdges, newEdges)) {
								edgesHeld = false;
								break;
							}
						}
					}
				}
				if (edgesHeld && session != null) {
					build.demandReached = snapshot.reached;
					build.demandStubs = snapshot.stubs;
					build.demandSortedNames = snapshot.sortedNames;
					build.demandStubsByName = snapshot.stubsByName;
					build.unreachedRuntimeFlags = snapshot.unreachedRuntimeFlags;
					build.unreachedFastPaths = snapshot.unreachedFastPaths;
					build.demandLowered = fastLowered;
					build.demandSkipped = snapshot.skippedCount;
					build.demandSkippedIds = snapshot.skippedIds;
					context.state.lastBuild.demandLowered = build.demandLowered;
					context.state.lastBuild.demandSkipped = build.demandSkipped;
					build.regenerated = FrontendCompilation.uniqueSorted(regenerated);
					build.irGenerationDoneAt = now();
					return;
				}
			}
		}

		// Full on-demand walk: collect candidates across all build modules, using current owner on duplicates.
		var owners = build.semanticAssembly.owners,
			readyIr = new compiler.core.Symbol.SymbolMap<IrFunction>(),
			structurePrinters = FrontendIrAssemblyPhase.seedStructurePrinters(build, readyIr),
			deferredTyped = new compiler.core.Symbol.SymbolMap<compiler.types.TypedAst.TypedFunction>(),
			deferredHeaderOnly:Null<compiler.core.Symbol.SymbolMap<compiler.types.TypedAst.TypedFunction>> = null,
			fallbackModules:Null<compiler.core.Symbol.SymbolMap<String>> = null,
			pendingToClear:Array<{module:String, name:String, hasTyped:Bool}> = [];
		for (moduleName in build.names) {
			var state = modules.get(moduleName);
			if (state == null)
				continue;
			for (fnName => unit in state.units.all) {
				var owner = owners.get(fnName);
				if (owner != null && owner != moduleName)
					continue;
				var symId = compiler.core.Symbol.SymbolTable.intern(fnName),
					ir = unit.irPending ? null : unit.ir;
				if (ir != null && build.loweringFactsChanged
					&& lowering.staleIr(queries, generation, ir.symbol.id, ir))
					ir = null;
				if (ir != null) {
					readyIr.set(symId, ir);
				} else if (unit.typed != null) {
					var typedFn = unit.typed;
					if (typedFn.releasedReaches != null && unit.irDeferred) {
						if (deferredHeaderOnly == null)
							deferredHeaderOnly =
								new compiler.core.Symbol.SymbolMap<compiler.types.TypedAst.TypedFunction>();
						deferredHeaderOnly.set(symId, typedFn);
					} else if (typedFn.releasedReaches != null) {
						readyIr.set(symId, releasedIr(generation, typedFn));
					} else {
						deferredTyped.set(symId, typedFn);
						if (unit.irPending)
							pendingToClear.push({module: moduleName, name: fnName, hasTyped: true});
					}
					if (owner == null) {
						if (fallbackModules == null)
							fallbackModules = new compiler.core.Symbol.SymbolMap<String>();
						fallbackModules.set(symId, moduleName);
					}
				} else if (unit.irPending) {
					if (state.units.typedAt(fnName) != 0)
						throw new InternalError('Pending IR function "$fnName" has no typed function');
					pendingToClear.push({module: moduleName, name: fnName, hasTyped: false});
				}
			}
		}

		var threads = compiler.ir.pipeline.IrFunctionStages.irThreads(),
			scratch = compiler.ir.analysis.IrEdges.scratch(),
			prepared = new PreparedEdges(),
			previousIr = build.demandPreviousIr,
			freeWorkers:Array<IrGenerator> = [],
			workersLock = new std.thread.Mutex();
		var walk = compiler.ir.gen.IrDemandWalk.run(generator, build.objects, build.interfaces, build.irNatives,
			build.irCNatives, staticFields, readyIr, deferredTyped, deferredHeaderOnly, demandRoots(build), rp.probes,
			declaredMethods, stageMemos, wave -> {
				var waveCount = wave.length,
					preGenerated:Null<Array<Null<IrFunction>>> = null,
					preReads:Null<Array<Null<compiler.ir.gen.IrGenerator.LoweringReads>>> = null,
					preEdges:Null<Array<Null<compiler.ir.analysis.IrEdges>>> = null;
				if (threads > 1 && waveCount >= 64) {
					var generatedIr:Array<Null<IrFunction>> = [],
						generatedReads:Array<Null<compiler.ir.gen.IrGenerator.LoweringReads>> = [],
						generatedEdges:Array<Null<compiler.ir.analysis.IrEdges>> = [];
					generatedEdges.resize(waveCount);
					generatedIr.resize(waveCount);
					generatedReads.resize(waveCount);
					var waveWorkers:Array<IrGenerator> = [];
					compiler.core.Parallel.forEachWith(waveCount, threads, () -> {
						workersLock.acquire();
						var worker = freeWorkers.pop();
						if (worker == null)
							worker = generator.workerClone();
						waveWorkers.push(worker);
						workersLock.release();
						return worker;
					}, (index, worker) -> {
						checkCancelled(build.token);
						var ir = worker.generateFunction(wave[index]);
						generatedIr[index] = ir;
						generatedReads[index] = worker.takeReads();
						generatedEdges[index] = worker.edgesOf(ir);
					}, 16);
					for (worker in waveWorkers)
						freeWorkers.push(worker);
					preGenerated = generatedIr;
					preReads = generatedReads;
					preEdges = generatedEdges;
				}
				var out:Array<IrFunction> = [];
				out.reserve(waveCount);
				for (index in 0...waveCount) {
					checkCancelled(build.token);
					var fn = wave[index],
						mod = owners.get(fn.name),
						fallbacks = fallbackModules;
					if (mod == null && fallbacks != null)
						mod = fallbacks.get(compiler.core.Symbol.SymbolTable.intern(fn.name));
					if (mod == null)
						throw new InternalError('Demand-lowered function "${fn.name}" has no owning module');
					var rawReads:Null<compiler.ir.gen.IrGenerator.LoweringReads>,
						ir:IrFunction;
					if (preGenerated != null && preReads != null && preGenerated[index] != null) {
						ir = preGenerated[index];
						rawReads = preReads[index];
					} else {
						generator.takeReads();
						ir = generator.generateFunction(fn);
						rawReads = generator.takeReads();
					}
					var prev = previousIr.get(fn.name),
						isGen = fn.origin != null || !owners.exists(fn.name);
					var committed = commitLowered(mod, fn, ir, rawReads, prev, isGen),
						edges = preEdges == null ? null : preEdges[index];
					// The one lowered now, not the last build's equal to it, which the session has edges for.
					if (edges != null && committed == ir)
						prepared.put(ir, edges);
					out.push(committed);
				}
				return out;
			}, ir -> {
			var edges = demandEdges;
			return edges != null ? edges.made(ir, fn -> prepared.take(fn) ?? compiler.ir.analysis.IrEdges.ofTypes(fn))
				: prepared.take(ir) ?? compiler.ir.analysis.IrEdges.ofTypes(ir, scratch);
		});
		for (worker in freeWorkers)
			worker.releaseScratch();
		// Clear any lowering reads accumulated while generating declaration stubs or provider rows.
		generator.takeReads();
		if (walk.missingBodies.length > 0) {
			var missing:Array<{module:String, name:String}> = [];
			for (fnName in walk.missingBodies) {
				var needed:Null<String> = fnName, holder:Null<String> = null;
				while (needed != null) {
					var mod = owners.get(needed);
					if (mod == null && fallbackModules != null)
						mod = fallbackModules.get(compiler.core.Symbol.SymbolTable.intern(needed));
					mod = mod ?? holder;
					if (mod == null)
						break;
					missing.push({module: mod, name: needed});
					holder = mod;
					needed = madeWith(modules.get(mod), needed);
				}
			}
			throw new BuildRetries.DemandBodiesNeeded(missing);
		}

		for (entry in pendingToClear) {
			var symId = compiler.core.Symbol.SymbolTable.intern(entry.name);
			if (walk.reached.exists(symId))
				continue;
			var writable = context.state.writableState(entry.module, build.rollbackModules);
			if (entry.hasTyped)
				writable.units.setIrDeferred(entry.name, true);
			else
				writable.units.setTypedBody(entry.name, false);
			writable.units.setIrPending(entry.name, false);
		}
		var demandStubs = walk.stubs;
		if (structurePrinters != null) {
			for (symId in structurePrinters.keys()) {
				walk.reached.remove(symId);
				walk.stubSet.remove(symId);
				walk.skippedIds.remove(symId);
				readyIr.remove(symId);
			}
			var filteredStubs:Array<IrFunction> = [];
			for (stub in demandStubs)
				if (!structurePrinters.exists(stub.symbol.symbolId()))
					filteredStubs.push(stub);
			demandStubs = filteredStubs;
		}

		if (declaredMethods) {
			var runtimeSymbols:Map<String, String> = [
				for (native in build.irNatives)
					if (native.symbol != native.name) native.name => native.symbol
			];
			var fpMap:Map<String, Bool> = [], flags = 0;
			inline function scanCachedNeeds(symId:compiler.core.Symbol.SymbolId, ir:Null<IrFunction>):Void {
				var cached = session == null ? null : session.liveRuntimeNeeds.get(IrSymbol.ofSymbol(symId)
					.functionKey());
				if (cached != null) {
					flags |= cached.flags;
					if (cached.fastPaths != null)
						for (fp in cached.fastPaths)
							fpMap.set(fp, true);
				} else if (ir != null) {
					var needs = compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds.of(ir, stageMemos)
						.resolve(-1, declared -> compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds
						.ofCall(false, runtimeSymbols.get(declared) ?? declared));
					flags |= needs.flags;
					for (fp in needs.fastPaths)
						fpMap.set(fp, true);
				}
			}
			for (symId => fn in deferredTyped)
				if (!walk.reached.exists(symId)) {
					if (fn.body != null)
						flags |= compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds.scanTyped(fn, runtimeSymbols,
							fpMap);
					else
						scanCachedNeeds(symId, null);
				}
			for (symId => ir in readyIr)
				if (!walk.reached.exists(symId))
					scanCachedNeeds(symId, ir);
			if (deferredHeaderOnly != null)
				for (symId => _ in deferredHeaderOnly)
					if (!walk.reached.exists(symId))
						scanCachedNeeds(symId, null);
			build.unreachedRuntimeFlags = flags;
			build.unreachedFastPaths = [for (fp in fpMap.keys()) fp];
			std.Comparison.sort(build.unreachedFastPaths);
		}

		build.demandReached = walk.reached;
		build.demandStubs = demandStubs;
		build.demandLowered = walk.loweredCount + fastLowered;
		build.demandSkipped = walk.skippedCount;
		build.demandSkippedIds = walk.skippedIds;
		context.state.lastBuild.demandLowered = build.demandLowered;
		context.state.lastBuild.demandSkipped = build.demandSkipped;
		if (session != null && !checkReuse) {
			var snap = new compiler.ir.gen.IrDemandWalk.DemandIrSnapshot(build.semanticAssembly.entryPoint,
				context.exportedFunctions(), declaredMethods,
				context.isWasmTarget(), build.objects, build.interfaces, build.irNatives, build.irCNatives,
				staticFields, rp.probeVersions, walk.reached, demandStubs, walk.stubSet, walk.createdClassIds,
				walk.created, walk.seenSites, walk.calledNatives, walk.seenGlobals, walk.stringUsed,
				build.unreachedRuntimeFlags, build.unreachedFastPaths, walk.skippedCount, walk.skippedIds);
			session.demandIrSnapshot = snap;
			build.demandSortedNames = snap.sortedNames;
			build.demandStubsByName = snap.stubsByName;
		}
		build.regenerated = FrontendCompilation.uniqueSorted(regenerated);
		build.irGenerationDoneAt = now();
	}

	static function sameProviderRow(row:Null<{subject:compiler.ir.Ir.IrType, operation:String}>,
			provides:compiler.core.Provides<compiler.ir.Ir.IrType>):Bool
		return switch [row, provides] {
			case [null, None]: true;
			case [r, Serves(t, op)] if (r != null): r.operation == op && compiler.ir.IrTypeIdentity.same(r.subject, t);
			default: false;
		};

	/** The objects among `made` (this build's closure objects) that typing `fn` made: the environment it runs in, its locals' cells. */
	static function objectsMadeBy(fn:compiler.types.TypedAst.TypedFunction,
			made:Map<String, IrObject>):Null<Array<IrObject>> {
		var environment = fn.owner == null ? null : made.get(fn.owner),
			result = environment == null ? null : [environment];
		for (cell in fn.cells) {
			var object = made.get(cell);
			if (object != null) {
				if (result == null)
					result = [];
				result.push(object);
			}
		}
		return result;
	}

	/**
	 * Gives function `name` of `state`, which a build copied for writing, the objects it made, or none when null. An object made
	 * again the same is the one the function had, so what compares objects downstream finds the same object.
	 */
	static function keepMadeObjects(state:ModuleState, name:String, objects:Null<Array<IrObject>>):Void {
		var unit = state.units.get(name), previous = unit == null ? null : unit.made;
		if (objects != null && previous != null)
			for (index in 0...objects.length)
				for (object in previous)
					if (compiler.ir.IrDeclarationEquality.sameObject(object, objects[index]))
						objects[index] = object;
		state.units.setMade(name, objects);
	}

	/**
	 * Makes the facts retention reads of a unit's IR while the IR is at hand, in a compile that keeps its session: the next build
	 * retains from them rather than reading every body again, and the query store writes them with the unit.
	 */
	static inline function keepIrFacts(context:CompilationContext, ir:IrFunction):Void {
		var scope = context.session;
		if (scope != null)
			ModuleFunctionEdges.UnitIrFacts.within(scope.unitIrFacts, ir);
	}

	/** Check mode: every object this build's typing made for closures has a function that made it, which keeps it. */
	static function checkClosureObjectsOwned(functions:Array<compiler.types.TypedAst.TypedFunction>,
			made:Map<String, IrObject>):Void {
		var owned:Map<String, Bool> = [];
		for (fn in functions) {
			var objects = objectsMadeBy(fn, made);
			if (objects != null)
				for (object in objects)
					owned.set(object.name, true);
		}
		for (name in made.keys())
			if (!owned.exists(name))
				throw new InternalError('the closure object "$name" has no function that made it');
	}

	/**
	 * Records what each unit typed in this build read, as of this build's revision, with the module whose state holds it: the next
	 * build types it again only when one of those facts changed after that. The records are written in the build's transaction,
	 * which taking the build commits (`DeclarationFacts.recordUnit`).
	 */
	static function publishUnitReads(build:FrontendBuild):Void {
		var reads = build.reads;
		if (reads == null)
			return;
		var context = build.context,
			facts = context.state.declarationFacts,
			owners = build.semanticAssembly.owners;
		var specializationMethods:Null<Map<String, String>> = null;
		var modulesByPath:Null<Map<String, String>> = null,
			pathLookups = 0,
			lastPath:Null<String> = null,
			lastModule:Null<String> = null;
		function moduleForPath(path:String):Null<String> {
			if (path == lastPath)
				return lastModule;
			var map = modulesByPath;
			if (map != null) {
				var found = map.get(path);
				lastPath = path;
				lastModule = found;
				return found;
			}
			pathLookups++;
			if (pathLookups > 8) {
				var built:Map<String, String> = [];
				for (name in build.names) {
					var state = context.state.modules.get(name);
					if (state != null)
						built.set(state.source.path, name);
				}
				modulesByPath = built;
				var found = built.get(path);
				lastPath = path;
				lastModule = found;
				return found;
			}
			for (name in build.names) {
				var state = context.state.modules.get(name);
				if (state != null && state.source.path == path) {
					lastPath = path;
					lastModule = name;
					return name;
				}
			}
			lastPath = path;
			lastModule = null;
			return null;
		}
		for (unit => read in reads.units) {
			var module = unitModule(build, unit, owners)
				?? build.semanticAssembly.defaultUnits.get(unit);
			// A type's declaration is its module's, found by the file that declares it.
			var declared = module == null ? reads.declaredIn.get(unit) : null;
			if (declared != null)
				module = moduleForPath(declared);
			if (module == null && compiler.semantic.GeneratedNames.isOwnerSpecialization(unit)) {
				if (specializationMethods == null)
					specializationMethods = [
						for (classDecl in build.typed().classes)
							if (classDecl.specializationOrigin != null && classDecl.methods.length > 0)
							classDecl.name => classDecl.methods[0].name
					];
				var method = specializationMethods.get(unit);
				if (method != null)
					module = unitModule(build, method, owners)
						?? build.semanticAssembly.defaultUnits.get(method);
			}
			// A unit no function holds (a generic body typed for its errors alone) is read by nothing; an interface's default is
			// its module's.
			if (module == null)
				continue;
			// A unit typed for its errors alone uses nothing of the program's: what it used is kept only while code asks for it.
			// A declaration asks for none either: the owners its fields name are the program's while a body uses them.
			var specializations:Null<Array<Int>> = null;
			if (!reads.checkOnly.exists(unit) && declared == null)
				for (fact in read)
					if (facts.aspect(fact) == compiler.semantic.DeclarationFacts.FactAspect.Unit
						&& compiler.semantic.GeneratedNames.isSpecialization(facts.name(fact))) {
						if (specializations == null)
							specializations = [];
						specializations.push(fact);
					}
			var id = facts.id(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit);
			// A declaration only re-checked by DeclarationIndex (not re-typed by ProgramTyper) must not overwrite an
			// existing record that also holds its typing reads.
			if (declared != null && !reads.typedDeclarations.exists(unit) && facts.unitRecord(id) != null)
				continue;
			facts.recordUnit(id,
				new compiler.semantic.DeclarationFacts.UnitReads(facts.revision, facts.withoutCoveredFields(read),
				module, specializations,
				reads.standalone.exists(unit), compiler.semantic.GeneratedNames.isSpecialization(unit)
				? context.state.genericSpecializations.takeProduced(unit) : null));
		}
	}

	/**
	 * Keeps with each unit's module the structures it met in this build (`ModuleStructures`): a unit typed again gives its own, and
	 * one this build only registered (a kept function's signature) adds to what it had. A function made for one typed again (a
	 * function adapter, a lambda) was made again with it and gives its own, or it would keep a structure its types no longer
	 * name. A generic function's specialization whose
	 * reads this build recorded was typed again too, as a shared unit, which `typedUnits` leaves out: the structures its signature
	 * reaches change with its generic's types, so it gives its own as well. A module is written only when what it keeps changes.
	 */
	static function publishStructures(build:FrontendBuild):Void {
		var context = build.context, met = build.anonymousUnits;
		// Nothing reads them past this: the modules keep what a later build lists.
		build.anonymousUnits = [];
		if (context.session == null)
			return;
		var owners = build.semanticAssembly.owners, typed = build.typedUnits, reads = build.reads;
		function retypedSpecialization(unit:String):Bool {
			var r = reads;
			return compiler.semantic.GeneratedNames.isSpecialization(unit) && r != null && r.units.exists(unit);
		}
		function publish(unit:String, types:Null<Array<compiler.types.TypedAst.TypedAnonymous>>):Void {
			// A generic owner's specialization keeps the structures of its members, and of what was made for them (their lambdas,
			// their helpers), itself (`SessionState.ownerSpecializations`), and goes with them when no code asks for it any more.
			// What was made for a function typed again was made again with it, so it gives its own too.
			var made = unit,
				fn = build.typedByName.get(unit),
				again = typed.exists(unit) || retypedSpecialization(unit);
			while (true) {
				if (compiler.semantic.GeneratedNames.inOwnerSpecialization(made))
					return;
				var origin = fn == null ? null : fn.origin;
				if (origin == null)
					break;
				made = origin;
				again = again || typed.exists(origin);
				fn = build.typedByName.get(origin);
			}
			var module = unitModule(build, unit, owners),
				state = module == null ? null : context.state.modules.get(module);
			if (module == null || state == null)
				return;
			var structures = state.structures(),
				kept = structures == null ? null : structures.get(unit);
			if (!again && kept != null && types != null)
				types = unionByName(kept, types);
			if (sameStructures(kept, types))
				return;
			ModuleStructures.set(context.session, context.state.writableState(module, build.rollbackModules), unit,
				types);
		}
		for (unit => types in met)
			publish(unit, types);
		for (unit in typed.keys())
			if (!met.exists(unit))
				publish(unit, null);
		if (reads != null)
			for (unit in reads.units.keys())
				if (!met.exists(unit) && !typed.exists(unit) && retypedSpecialization(unit))
					publish(unit, null);
	}

	/** The structures of `left` and `right`, each ordered by name, as one list ordered by name. */
	static function unionByName(left:Array<compiler.types.TypedAst.TypedAnonymous>,
			right:Array<compiler.types.TypedAst.TypedAnonymous>):Array<compiler.types.TypedAst.TypedAnonymous> {
		var result:Array<compiler.types.TypedAst.TypedAnonymous> = [], at = 0, from = 0;
		while (at < left.length || from < right.length) {
			var compared = at >= left.length ? 1 : from >= right.length ? -1 : std.Comparison.compare(left[at].name,
				right[from].name);
			if (compared <= 0) {
				result.push(left[at++]);
				if (compared == 0)
					from++;
			} else
				result.push(right[from++]);
		}
		return result.length == left.length ? left : result;
	}

	static function sameStructures(left:Null<Array<compiler.types.TypedAst.TypedAnonymous>>,
			right:Null<Array<compiler.types.TypedAst.TypedAnonymous>>):Bool {
		if (left == right)
			return true;
		if (left == null || right == null)
			return false;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].name != right[index].name)
				return false;
		return true;
	}

	/**
	 * The module whose state holds unit `unit`: its function's, the class's for a field initializer or an inline constant, the
	 * module of the code that first asked for a specialization, and its subject's for a shared helper.
	 */
	static function unitModule(build:FrontendBuild, unit:String, owners:Map<String, String>):Null<String> {
		var typedByName = build.typedByName, owner = build.ownerOf(unit);
		if (owner != null)
			return owner;
		var typed = typedByName.get(unit);
		if (typed != null)
			return resolveFunctionModule(build, typed, owners, typedByName, null);
		return UnitKind.module(unit, owners);
	}

	/**
	 * Each unannotated declaration typed in this build publishes the type it was typed with (`ModuleSessionRecord.declarationTypeDigests`).
	 * Those whose type differs from the one published before are left for `checkReadersTyped`.
	 */
	static function publishDeclarationTypeDigests(build:FrontendBuild, scope:SessionScope):Void {
		var context = build.context,
			owners = build.semanticAssembly.owners,
			inferred = build.semanticAssembly.inferredDeclarations,
			changed = build.changedDeclarations;
		function publish(module:Null<String>, declaration:String, type:CompilerType):Void {
			if (module == null)
				return;
			var state = context.state.modules.get(module);
			if (state == null)
				return;
			var record = state.sessionRecord,
				digest = SemanticSignature.type(type),
				before = record == null ? null : record.declarationTypeDigests.get(declaration);
			if (before == digest)
				return;
			if (before != null)
				changed.push({declaration: declaration, before: before, after: digest});
			var writable = context.state.writableState(module, build.rollbackModules);
			scope.moduleRecord(writable).declarationTypeDigests.set(declaration, digest);
		}
		var typedNew = build.typed(),
			previous = context.state.typedDeclarations,
			previousClasses = previous == null ? null : previous.classes,
			classes = typedNew.classes;
		for (fn in typedNew.functions)
			if (inferred.exists(fn.name) && fn == build.typedByName.get(fn.name))
				publish(owners.get(fn.name), fn.name,
					TFunction([for (argument in fn.arguments) argument.type], fn.result, []));
		if (changed.length > 1)
			changed.sort((left, right) -> std.Comparison.compare(left.declaration, right.declaration));
		for (index in 0...classes.length) {
			var classDecl = classes[index];
			// An unchanged TypedClass kept by identity from the last committed build already has its field digests published.
			if (previousClasses != null && index < previousClasses.length && previousClasses[index] == classDecl)
				continue;
			for (field in classDecl.fields) {
				var key = classDecl.name + "." + field.name;
				if (inferred.exists(key))
					publish(owners.get(classDecl.name + ".new"), key, field.type);
			}
		}
	}

	/**
	 * For `--check-reuse`: a declaration whose type changed (`publishDeclarationTypeDigests`) must have had every reader recorded
	 * against it typed again: a reader that kept its body was typed against the old type, which a fresh build would not do. After
	 * the prune, which drops the records of the functions the program no longer has: those are not typed again.
	 */
	public static function checkReadersTyped(build:FrontendBuild):Void {
		var owners = build.semanticAssembly.owners,
			facts = build.context.state.declarationFacts,
			reads = build.reads;
		for (change in build.changedDeclarations) {
			// The unit that gives the declaration its type, which its readers read (`TypingSession.readUnit`).
			var unit = inferredUnit(change.declaration, owners, build.typed());
			var fact = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit);
			if (fact < 0)
				continue;
			for (id in 0...facts.resultLimit) {
				var record = facts.unitRecord(id);
				if (record == null || build.names.indexOf(record.module) < 0 || record.reads.indexOf(fact) < 0)
					continue;
				var reader = facts.name(id);
				if (reads == null || !reads.units.exists(reader))
					throw new InternalError('--check-reuse: "${change.declaration}" changed type from ${change.before} to ${change.after}, '
						+ 'but "$reader", which read it, kept the body typed against the old one');
			}
		}
	}

	/** The unit that types unannotated declaration `declaration`: its function, or its field's initializer or inline constant. */
	static function inferredUnit(declaration:String, owners:Map<String, String>, typed:TypedProgram):String {
		if (owners.exists(declaration)
			&& !owners.exists(QualifiedName.parentOrEmpty(declaration) + ".new"))
			return declaration;
		var owner = QualifiedName.parentOrEmpty(declaration),
			name = QualifiedName.last(declaration);
		for (classDecl in typed.classes)
			if (classDecl.name == owner)
				for (field in classDecl.fields)
					if (field.name == name)
						return field.isInline ? UnitKind.inlineConstant(declaration)
							: UnitKind.initializer(owner, name);
		return declaration;
	}

	/** Whether `fn` is a class's copy of an interface default, or made from one (a lambda in it). */
	public static function defaultCopy(build:FrontendBuild, fn:compiler.types.TypedAst.TypedFunction):Bool {
		var copies = build.semanticAssembly.defaultCopies, origin = fn.origin;
		return copies.exists(fn.name) || (origin != null && copies.exists(origin));
	}

	/**
	 * Keeps the signature of each unannotated function this build typed in its module, for the next build to seed. A function this
	 * build selected but did not type (a generic one nothing read) loses its entry, which its edit may have made wrong.
	 */
	static function publishInferredSignatures(build:FrontendBuild, scope:SessionScope):Void {
		var context = build.context,
			owners = build.semanticAssembly.owners,
			selected = build.semanticAssembly.selected;
		if (!Maps.isEmpty(selected))
			for (key in selected.keys())
				if (!build.inferredSignatures.exists(key)) {
					var module = owners.get(key);
					if (module == null)
						continue;
					var state = context.state.modules.get(module);
					if (state != null && state.inferredSignature(key) != null)
						scope.moduleRecord(context.state.writableState(module, build.rollbackModules))
							.inferredSignatures.remove(key);
				}
		for (key => signature in build.inferredSignatures) {
			var module = owners.get(key);
			if (module != null && context.state.modules.exists(module))
				scope.moduleRecord(context.state.writableState(module, build.rollbackModules))
					.inferredSignatures.set(key, signature);
		}
	}

	/**
	 * Records in each module the bodies this build typed, kept or pruned, and forgets those that changed and that it did not
	 * type: the next build selects and walks by them (`ModuleUnit.typedBody`).
	 */
	static function publishTypedBodies(build:FrontendBuild):Void {
		var context = build.context, owners = build.semanticAssembly.owners, selected = build.semanticAssembly.selected;
		function record(name:String, typed:Bool):Void {
			var module = owners.get(name), state = module == null ? null : context.state.modules.get(module);
			if (module == null || state == null)
				return;
			if (state.units.typedBody(name) == typed)
				return;
			var writable = context.state.writableState(module, build.rollbackModules);
			writable.units.setTypedBody(name, typed);
		}
		for (name in selected.keys())
			record(name, true);
		for (name in build.semanticAssembly.invalidated.keys())
			if (!selected.exists(name))
				record(name, false);
	}

	/** The names of the helpers the typer generates, by what they implement (equality, hash, enum methods, flags, raw values, key paths). */
	static final helperPrefixes = [
		compiler.types.typing.generators.ValueEqualityGenerator.PREFIX,
		compiler.types.typing.enums.EnumEqualityGenerator.EQUALS_PREFIX,
		compiler.types.typing.enums.EnumEqualityGenerator.REFLECTIVE_PREFIX,
		compiler.types.typing.generators.HashGenerator.HASH_PREFIX,
		compiler.types.typing.generators.CompareGenerator.COMPARE_PREFIX,
		compiler.types.typing.enums.EnumConformanceMethods.PREFIX,
		compiler.types.typing.generators.FlagsGenerator.PREFIX,
		compiler.types.typing.enums.RawEnumGenerator.PREFIX,
		compiler.types.typing.keypaths.KeyPathTyping.HELPER_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.WIRE_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.JSON_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.PLAIN_JSON_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.TOML_PREFIX,
		compiler.types.typing.generators.WireCodecGenerator.SCHEMA_PREFIX,
		compiler.types.typing.generators.TypeInfoGenerator.PREFIX
	];

	/**
	 * Check mode, at publication: every call of a generated helper in a function of the program names a function the program holds. A helper
	 * dropped while another function still calls it would otherwise surface as an unknown call when the IR is verified, or not at all.
	 */
	public static function checkHelperCalls(modules:Map<String, ModuleState>, names:Array<String>):Void {
		var held:Map<String, Bool> = [];
		for (name in names) {
			var state = modules.get(name);
			if (state != null) {
				// An analysis (no IR) holds typed functions only; a build holds both.
				for (cached => unit in state.units.all)
					if (unit.typed != null || unit.ir != null)
						held.set(cached, true);
			}
		}
		for (name in names) {
			var state = modules.get(name);
			if (state == null)
				continue;
			for (cached => unit in state.units.all) {
				var body = unit.ir;
				if (body == null)
					continue;
				// An analysis retypes a function without lowering it again: until it is, the body kept is the old one, which is not the program.
				if (state.units.irPending(cached))
					continue;
				var rows = body.encodedBody();
				for (row in rows.rows()) {
					var op = rows.opcode(row);
					if (op != compiler.ir.IrOpcode.Call && op != compiler.ir.IrOpcode.StaticClosure)
						continue;
					var callee = rows.symbol(row).name;
					if (held.exists(callee))
						continue;
					for (prefix in helperPrefixes)
						if (callee.startsWith(prefix))
							throw new InternalError('generated helper "$callee" is called by "$cached" but the program holds no such function');
				}
			}
		}
	}

	/**
	 * A lambda is retyped, kept and owned with the function it is written in, which it records as its origin; invalidation
	 * relies on that and would skip a lambda that did not. So the two must agree: a function named like a lambda is a
	 * `Lambda` with an origin, and nothing else is.
	 */
	static function checkLambdaOrigin(fn:compiler.types.TypedAst.TypedFunction):Void {
		var named = LambdaName.is(fn.name),
			kind = fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda;
		if (named != kind || (kind && fn.origin == null))
			throw new InternalError('Typed function "${fn.name}" disagrees about being a lambda: named like one: $named, origin kind lambda: $kind, origin: ${fn.origin}');
	}

	/**
	 * Whether `fn` is a helper made for no function (`HelperRequests.subjectOrigin`). A build that keeps none from the last makes
	 * each anew, as a restarted session does, so it counts as retyped only when its IR changes, and one an earlier analysis
	 * typed and left without IR is not changed by being lowered for the first time.
	 */
	static inline function sharedHelper(fn:compiler.types.TypedAst.TypedFunction):Bool
		return compiler.types.typing.HelperRequests.originSubject(fn.origin) != null;

	/**
	 * The module of typed function `fn`: its declaration's, or for a generated function its origin's (`FrontendBuild.subjectModule`
	 * for a shared helper's subject), followed through the functions generated functions are made for.
	 */
	static function resolveFunctionModule(build:FrontendBuild, fn:compiler.types.TypedAst.TypedFunction,
			owners:Map<String, String>,
			typedByName:std.collections.HashMap<String, compiler.types.TypedAst.TypedFunction>,
			visiting:Null<Map<String, Bool>>, ?classes:Array<compiler.types.TypedAst.TypedClass>):String {
		var existing = build.ownerOf(fn.name);
		if (existing != null)
			return existing;
		if (visiting != null && visiting.exists(fn.name))
			throw new InternalError('Cyclic generated-function ownership involving "${fn.name}"');
		var origin = fn.origin;
		if (origin == null)
			throw new InternalError('No source module owns typed function "${fn.name}" (origin: ${fn.origin})');
		var module:String;
		var originOwner = build.ownerOf(origin) ?? build.subjectModule(origin);
		if (originOwner != null)
			module = originOwner;
		else {
			var initOwner = UnitKind.module(origin, owners),
				originFn = initOwner == null ? typedByName.get(origin) : null;
			// A helper kept as it is can have been made for a method of a class no source declares that the build carries without
			// typing it (an enum's interface adapter): its module is that method's.
			if (initOwner == null && originFn == null && classes != null)
				originFn = carriedMethod(classes, origin);
			if (initOwner != null)
				module = initOwner;
			else if (originFn != null) {
				var active = visiting ?? new Map<String, Bool>();
				active.set(fn.name, true);
				module = resolveFunctionModule(build, originFn, owners, typedByName, active, classes);
				active.remove(fn.name);
			} else
				throw new InternalError('No source module owns typed function "${fn.name}" (origin: ${fn.origin})');
		}
		build.recordExtraOwner(fn.name, module);
		return module;
	}

	static function carriedMethod(classes:Array<compiler.types.TypedAst.TypedClass>,
			name:String):Null<compiler.types.TypedAst.TypedFunction> {
		var owner = QualifiedName.parentOrEmpty(name);
		for (classDecl in classes)
			if (classDecl.name == owner)
				for (method in classDecl.methods)
					if (method.name == name)
						return method;
		return null;
	}

	static inline function now():Float
		return Clock.unixTime() * 1000.0;

	static inline function checkCancelled(token:Null<CancellationToken>):Void {
		var current = token;
		if (current != null)
			current.check();
	}
}
