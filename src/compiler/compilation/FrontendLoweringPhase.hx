package compiler.compilation;

import compiler.compilation.BuildRetries;
import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Provides.ProviderOperation;
import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrEdges.IrEdgeKind;
import compiler.ir.analysis.IrReachability.IrConstructed;
import compiler.ir.analysis.IrTypeAwareWalk;
import compiler.ir.analysis.PreparedEdges;
import compiler.ir.gen.IrDemandWalk.DemandWalkResult;
import compiler.ir.gen.IrGenerator;
import compiler.ir.gen.IrMethodReferences;
import compiler.ir.gen.IrValueAndArrayLowering;
import compiler.ir.passes.IrTargetLowering;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.modules.ModuleState;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.LambdaName;
import compiler.semantic.SemanticSignature;
import compiler.semantic.UnitKind;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.FunctionOriginKind;
import compiler.types.TypedAst.LintFact;
import compiler.types.TypedAst.TypedFunction;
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
		build.typedByName = [];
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
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction> = [],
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
		if (compiler.semantic.SemanticAssembly.isSettledLazy(build.semanticAssembly)) {
			if (!hasDeferred) {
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
			if (!checkReuse && !context.livePatching && !context.isWasmTarget()
				&& context.state.lastBuild.demandAllReadyReached
				&& session != null && session.storedPipelineSnapshot.hasPending()) {
				var stubs:Array<IrFunction> = [],
					stubNames = context.state.lastBuild.demandStubNames,
					ok = true;
				if (stubNames.length > 0) {
					var owners = build.semanticAssembly.owners,
						generation = context.state.irGeneration;
					for (stubName in stubNames) {
						var keptStub = generation.kept(IrSymbol.of(stubName).id);
						if (keptStub != null) {
							stubs.push(keptStub);
							continue;
						}
						var owner = owners.get(stubName),
							mod = owner == null ? null : modules.get(owner),
							typedFn = mod == null ? null : mod.units.typed(stubName);
						if (typedFn == null) {
							ok = false;
							break;
						}
						stubs.push(generator.generateDeclarationStub(typedFn));
					}
				}
				if (ok) {
					build.demandReached = null;
					build.demandStubs = stubs;
					build.demandLowered = 0;
					build.demandSkipped = 0;
					context.state.lastBuild.demandLowered = 0;
					context.state.lastBuild.demandSkipped = 0;
					build.regenerated = FrontendCompilation.uniqueSorted(regenerated);
					build.irGenerationDoneAt = now();
					return;
				}
			}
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
		var edgesOf = (ir:IrFunction) -> {
			var edges = demandEdges;
			return edges != null ? edges.made(ir, fn -> prepared.take(fn) ?? IrEdges.ofTypes(fn))
				: prepared.take(ir) ?? IrEdges.ofTypes(ir, scratch);
		};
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
			}, edgesOf);
		for (worker in freeWorkers)
			worker.releaseScratch();
		// Clear any lowering reads accumulated while generating declaration stubs or provider rows.
		generator.takeReads();
		if (walk.missingBodies.length > 0) {
			var missing:Array<{module:String, name:String}> = [],
				queued:Map<String, Bool> = [];
			for (fnName in DemandBodyClosure.collect(build, generator, walk, readyIr, deferredTyped,
				deferredHeaderOnly, staticFields, edgesOf)) {
				var needed:Null<String> = fnName, holder:Null<String> = null;
				while (needed != null) {
					var mod = owners.get(needed);
					if (mod == null && fallbackModules != null)
						mod = fallbackModules.get(SymbolTable.intern(needed));
					mod = mod ?? holder;
					if (mod == null)
						break;
					if (!queued.exists(needed)) {
						queued.set(needed, true);
						missing.push({module: mod, name: needed});
					}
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
		if (session != null && demandStubs.length > 0) {
			var generation = context.state.irGeneration, queries = context.state.queries;
			demandStubs = [for (stub in demandStubs) generation.put(queries, stub.symbol.id, stub)];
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

		var allReadyReached = true;
		for (symId in readyIr.keys())
			if (!walk.reached.exists(symId)) {
				allReadyReached = false;
				break;
			}
		var sortedStubNames = [for (stub in demandStubs) stub.name];
		std.Comparison.sort(sortedStubNames);
		build.demandReached = walk.reached;
		build.demandStubs = demandStubs;
		build.demandLowered = walk.loweredCount + fastLowered;
		build.demandSkipped = walk.skippedCount;
		build.demandSkippedIds = walk.skippedIds;
		context.state.lastBuild.demandLowered = build.demandLowered;
		context.state.lastBuild.demandSkipped = build.demandSkipped;
		context.state.lastBuild.demandAllReadyReached = allReadyReached;
		context.state.lastBuild.demandStubNames = sortedStubNames;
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
				facts.makeUnitReads(facts.revision, facts.withoutCoveredFields(read),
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
				if (record == null || build.names.indexOf(record.module) < 0 || !record.containsRead(fact))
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
			owners:Map<String, String>, typedByName:Map<String, compiler.types.TypedAst.TypedFunction>,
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

/**
 * Transitive closure of header-only bodies (`deferredHeaderOnly`) needed after `IrDemandWalk` stops at `walk.missingBodies`.
 *
 * The demand walk follows IR edges (`IrEdges`), which header-only restored functions lack until they are retyped. Retyping only
 * the frontier `walk.missingBodies` discovers each deeper call level, reflected method set, virtual override, dynamic provider,
 * or shared specialization only on a subsequent restart. Continuing from the completed walk's state (`walk.reached`,
 * `walk.createdClassIds`, `walk.created`, `walk.seenSites`, `walk.calledNatives`, `walk.stringUsed`) across `releasedReaches`,
 * `FactAspect.Unit` shared-unit reads, unreached `readyIr` edges, and native/reflection/dispatch/provider rules collects every
 * missing body up front so the retry converges in a single pass without touching unrelated modules.
 */
private class DemandBodyClosure {
	final generator:IrGenerator;
	final facts:compiler.ir.pipeline.ProgramFacts;
	final declarationFacts:DeclarationFacts;
	final walk:DemandWalkResult;
	final index:IrProgramIndex;
	final objectTable:IrObjectTable;
	final readyIr:SymbolMap<IrFunction>;
	final deferredTyped:SymbolMap<TypedFunction>;
	final headers:SymbolMap<TypedFunction>;
	final edgesOf:IrFunction->IrEdges;

	final nativesByName = new SymbolMap<IrNative>();
	final cNativesByName = new SymbolMap<IrCNative>();
	final staticTypes = new SymbolMap<IrType>();
	final dynamicSites = new SymbolMap<Array<SymbolId>>();

	final missing:Array<String> = [];
	final seen = new SymbolMap<Bool>();
	final seenNatives = new SymbolMap<Bool>();
	final seenUnits:Map<String, Bool> = [];
	final pendingTyped:Array<TypedFunction> = [];
	final pendingIr:Array<IrFunction> = [];

	final createdClasses = new SymbolMap<Bool>();
	final createdTypes:Map<Int, Bool> = [];
	final createdEnums = new SymbolMap<Bool>();
	final sitesByType = new SymbolMap<Array<String>>();
	final dynamicOps = new SymbolMap<Bool>();
	final erasedProcessed:Map<String, Bool> = [];
	final made:Map<String, Array<String>> = [];

	var derivedByOrigin:Null<Map<String, Array<IrObject>>> = null;
	var specializedOrigins:Null<Map<String, Bool>> = null;
	var providers:Null<SymbolMap<Map<Int, Array<IrSymbol>>>> = null;
	var providersByBaseOp:Null<SymbolMap<Array<IrSymbol>>> = null;

	var stringUsed:Bool;
	var reflectionCopyDone = false;
	var reflectionWriteDone = false;
	var reflectionToStringDone = false;
	var reflectionAllMethodsDone = false;
	var anyObservableObjectChecked = false;
	var hasAnyObservableObject = false;

	final exceptionId:SymbolId;
	final boxDynamicOpId:SymbolId;
	final viewDynamicOpId:SymbolId;
	final enumParamsOpId:SymbolId;
	final enumCreateOpId:SymbolId;
	final reflectConstructOpId:SymbolId;
	final reflectConstructEmptyOpId:SymbolId;
	final dynamicTestOpId:SymbolId;

	public static function collect(build:FrontendBuild, generator:IrGenerator, walk:DemandWalkResult,
			readyIr:SymbolMap<IrFunction>, deferredTyped:SymbolMap<TypedFunction>,
			deferredHeaderOnly:Null<SymbolMap<TypedFunction>>, staticFields:Array<IrStaticField>,
			@:escaping edgesOf:IrFunction->IrEdges):Array<String> {
		if (deferredHeaderOnly == null)
			return walk.missingBodies.copy();
		return new DemandBodyClosure(build, generator, walk, readyIr, deferredTyped, deferredHeaderOnly,
			staticFields, edgesOf).run();
	}

	function new(build:FrontendBuild, generator:IrGenerator, walk:DemandWalkResult,
			readyIr:SymbolMap<IrFunction>, deferredTyped:SymbolMap<TypedFunction>,
			headers:SymbolMap<TypedFunction>, staticFields:Array<IrStaticField>,
			@:escaping edgesOf:IrFunction->IrEdges) {
		this.generator = generator;
		this.facts = generator.facts;
		this.declarationFacts = build.context.state.declarationFacts;
		this.walk = walk;
		this.index = walk.index;
		this.objectTable = IrObjectTable.ofIndex(index);
		this.readyIr = readyIr;
		this.deferredTyped = deferredTyped;
		this.headers = headers;
		this.edgesOf = edgesOf;
		this.stringUsed = walk.stringUsed;

		exceptionId = SymbolTable.intern(StdlibNames.EXCEPTION);
		boxDynamicOpId = SymbolTable.intern(ProviderOperation.BoxDynamic);
		viewDynamicOpId = SymbolTable.intern(ProviderOperation.ViewDynamic);
		enumParamsOpId = SymbolTable.intern(ProviderOperation.ReflectParameters);
		enumCreateOpId = SymbolTable.intern(ProviderOperation.ReflectCreate);
		reflectConstructOpId = SymbolTable.intern(ProviderOperation.ReflectConstruct);
		reflectConstructEmptyOpId = SymbolTable.intern(ProviderOperation.ReflectConstructEmpty);
		dynamicTestOpId = SymbolTable.intern(ProviderOperation.DynamicTest);

		for (native in build.irNatives)
			nativesByName.set(SymbolTable.intern(native.name), native);
		for (native in build.irCNatives)
			cNativesByName.set(SymbolTable.intern(native.name), native);
		for (field in staticFields)
			staticTypes.set(SymbolTable.intern(field.name), IrTypeTools.valueType(field.type));
		for (name => ops in IrTypeAwareWalk.defaultDynamicSites())
			dynamicSites.set(SymbolTable.intern(name), [for (op in ops) SymbolTable.intern(op)]);

		// Seed sites, dynamic operations, and reflection flags already activated during `walk`.
		for (edge in walk.seenSites.keys())
			recordSite(SymbolTable.intern(IrEdges.siteType(edge)), IrEdges.siteMethod(edge));
		for (symId in walk.calledNatives.keys()) {
			var ops = dynamicSites.get(symId);
			if (ops != null)
				for (op in ops)
					dynamicOps.set(op, true);
			var native = nativesByName.get(symId);
			if (native != null) {
				if (native.symbol == IrTypeDescriptors.IS_INSTANCE)
					dynamicOps.set(dynamicTestOpId, true);
				if (native.name != IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD) {
					var s = native.symbol;
					if (s == "__reflect_copy" || s == "__reflect_object_copy")
						reflectionCopyDone = true;
					if (writesReflectedFields(s))
						reflectionWriteDone = true;
					if (s == "__std_string")
						reflectionToStringDone = true;
					if (reflectsMethods(s))
						reflectionAllMethodsDone = true;
				}
			}
		}

		// A lambda or an adapter is a function of its own that no call names: it is made by the function it came from.
		for (functions in [headers, deferredTyped])
			for (_ => fn in functions) {
				var origin = fn.origin;
				if (origin != null && origin != fn.name && fn.originKind != FunctionOriginKind.Specialization)
					addMade(origin, fn.name);
				var physical = fn.physicalOwner;
				if (physical != null && physical != fn.name && physical != origin)
					addMade(physical, fn.name);
			}
	}

	function addMade(owner:String, child:String):Void {
		var children = made.get(owner);
		if (children == null)
			made.set(owner, children = []);
		children.push(child);
	}

	function run():Array<String> {
		for (name in walk.missingBodies)
			reachSym(SymbolTable.intern(name));
		var typedNext = 0, irNext = 0;
		while (typedNext < pendingTyped.length || irNext < pendingIr.length) {
			while (typedNext < pendingTyped.length) {
				var fn = pendingTyped[typedNext++];
				compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfFunction(fn, followName, constructClass);
				followUnitReads(fn.name);
				if (fn.physicalOwner != null)
					followName(fn.physicalOwner);
				if (fn.dispatchEntry != null)
					followName(fn.dispatchEntry);
				var children = made.get(fn.name);
				if (children != null) {
					std.Comparison.sort(children);
					for (child in children)
						followName(child);
				}
			}
			while (irNext < pendingIr.length)
				followIr(pendingIr[irNext++]);
		}
		return missing;
	}

	inline function hasCandidate(symId:SymbolId):Bool
		return readyIr.exists(symId) || deferredTyped.exists(symId) || headers.exists(symId);

	inline function isClassCreated(id:SymbolId):Bool
		return walk.createdClassIds.exists(id) || createdClasses.exists(id);

	inline function isTypeCreated(tid:Int):Bool
		return walk.created.exists(tid) || createdTypes.exists(tid);

	function reachSym(symId:SymbolId):Void {
		if (symId.isNone() || walk.reached.exists(symId) || seen.exists(symId))
			return;
		var ir = readyIr.get(symId);
		if (ir != null) {
			seen.set(symId, true);
			pendingIr.push(ir);
			return;
		}
		var fn = deferredTyped.get(symId);
		if (fn != null) {
			seen.set(symId, true);
			pendingTyped.push(fn);
			return;
		}
		var header = headers.get(symId);
		if (header != null) {
			seen.set(symId, true);
			missing.push(header.name);
			pendingTyped.push(header);
		}
	}

	function followName(name:String):Void {
		var symId = SymbolTable.known(name);
		if (!symId.isNone()) {
			if (hasCandidate(symId))
				reachSym(symId);
			checkNativeOrSite(symId, name);
		}
		var parent = QualifiedName.parentOrEmpty(name);
		if (!parent.isEmpty()) {
			var member = QualifiedName.last(name);
			if (index.interfaceOf(parent) != null)
				addSite(parent, member, true);
			else if (member != "new" && member != "__init__" && index.object(parent) != null
				&& index.findMethodSymbol(parent, member) != null)
				addSite(parent, member, false);
			if (hasGenericOwnerSpecializations(parent))
				followErasedGeneric(parent, "call", member);
		}
	}

	function followUnitReads(unitName:String):Void {
		if (seenUnits.exists(unitName))
			return;
		seenUnits.set(unitName, true);
		var record = declarationFacts.unitRecord(declarationFacts.existing(FactAspect.Unit, unitName));
		if (record == null)
			return;
		for (i in 0...record.readCount) {
			var fact = record.readAt(i);
			if (declarationFacts.aspect(fact) != FactAspect.Unit)
				continue;
			var dep = declarationFacts.name(fact);
			if (dep == unitName)
				continue;
			var symId = SymbolTable.known(dep);
			if (!symId.isNone() && hasCandidate(symId))
				reachSym(symId);
			else
				followUnitReads(dep);
		}
	}

	function followIr(ir:IrFunction):Void {
		var edges = edgesOf(ir);
		for (i in 0...edges.length)
			followEdge(edges.at(i));
	}

	function followEdge(edge:Int):Void
		switch IrEdges.kindOf(edge) {
			case IrEdgeKind.Value:
				var tid = IrEdges.subject(edge);
				if (!isTypeCreated(tid) && tid >= IrTypeIds.SIMPLE_COUNT)
					switch IrTypeIds.type(tid) {
						case Obj(name):
							var nameStr = name.name(), object = index.objectById(name);
							if (object != null && IrConstructed.withoutConstruction(nameStr, object))
								createClass(nameStr);
						default:
					}
			case IrEdgeKind.Construct:
				var id = SymbolId.fromInt(IrEdges.subject(edge));
				if (!isClassCreated(id))
					createClass(id.name());
			case IrEdgeKind.Call:
				var symbol = IrEdges.symbolOf(edge);
				callTarget(symbol);
				dispatcherSite(symbol);
				enumHelper(symbol);
			case IrEdgeKind.StaticClosure:
				callTarget(IrEdges.symbolOf(edge));
			case IrEdgeKind.InstanceClosure:
				var symbol = IrEdges.symbolOf(edge);
				reachSym(symbol.symbolId());
				dispatcherSite(symbol);
				methodReferenceSite(symbol);
			case IrEdgeKind.Convert:
				createTypeId(IrEdges.subject(edge));
			case IrEdgeKind.GlobalRead:
				var type = staticTypes.get(SymbolId.fromInt(IrEdges.subject(edge)));
				if (type != null)
					createIrType(type);
			case IrEdgeKind.ClassSite:
				addSite(IrEdges.siteType(edge), IrEdges.siteMethod(edge), false);
			case IrEdgeKind.InterfaceSite:
				addSite(IrEdges.siteType(edge), IrEdges.siteMethod(edge), true);
			case IrEdgeKind.Thrown:
				markStringUsed();
			default:
		}

	function callTarget(target:IrSymbol):Void {
		var symId = target.symbolId();
		if (hasCandidate(symId)) {
			reachSym(symId);
			return;
		}
		switch target.request {
			case OptionalFieldMethod(_, _, method, _) | OptionalPlace(Call(_, method, _)):
				followName(method);
			case GenericErased(owner, op, member):
				followErasedGeneric(owner, op, member);
			default:
		}
		checkNativeOrSite(symId, target.name);
	}

	function checkNativeOrSite(symId:SymbolId, name:String):Void {
		if (seenNatives.exists(symId))
			return;
		seenNatives.set(symId, true);
		if (name.endsWith("." + IrValueAndArrayLowering.ObservableReadMethod)) {
			followName(StdlibNames.CREATE_OBSERVABLE_SOURCE);
			followName(StdlibNames.RECORD_OBSERVABLE_READ);
		}
		var cNative = cNativesByName.get(symId);
		if (cNative != null)
			createIrType(cNative.result);
		var native = nativesByName.get(symId);
		if (native != null) {
			createIrType(native.result);
			if (native.generatedFunctionDependencies != null)
				for (dependency in native.generatedFunctionDependencies)
					followName(dependency);
			var symbolName = native.symbol;
			if (symbolName == "__std_string")
				markStringUsed();
			followTypeDescriptorNative(symbolName);
			if (native.name != IrTargetLowering.DYNAMIC_OBJECT_SET_FIELD) {
				if ((symbolName == "__reflect_copy" || symbolName == "__reflect_object_copy") && !reflectionCopyDone) {
					reflectionCopyDone = true;
					if (anyObservableObject())
						followName(StdlibNames.RECORD_OBSERVABLE_CREATION);
				}
				if (writesReflectedFields(symbolName) && !reflectionWriteDone) {
					reflectionWriteDone = true;
					if (!facts.observableFieldBitsById.isEmpty() && anyObservableObject())
						followName(StdlibNames.OBSERVABLE_WRITE_STATUS);
				}
				if (symbolName == "__std_string" && !reflectionToStringDone) {
					reflectionToStringDone = true;
					for (object in index.objects()) {
						var method = index.findMethodSymbol(object.name, "toString");
						if (method != null)
							reachSym(method.symbolId());
					}
				}
				if (reflectsMethods(symbolName) && !reflectionAllMethodsDone) {
					reflectionAllMethodsDone = true;
					for (object in index.objects())
						for (method in object.methods)
							reachSym(method.functionName.symbolId());
				}
			}
		} else if (isArrayIndexStringNative(name))
			followName(StdlibNames.WASM_STRINGS_INT_TO_STRING);
		var ops = dynamicSites.get(symId);
		if (ops != null)
			for (op in ops)
				addDynamicOp(op);
	}

	function markStringUsed():Void {
		if (stringUsed)
			return;
		stringUsed = true;
		for (id in walk.createdClassIds.keys()) {
			var strMethod = index.findMethodSymbol(id.name(), "__string");
			if (strMethod != null)
				reachSym(strMethod.symbolId());
		}
		for (id in createdClasses.keys()) {
			var strMethod = index.findMethodSymbol(id.name(), "__string");
			if (strMethod != null)
				reachSym(strMethod.symbolId());
		}
	}

	function followTypeDescriptorNative(symbolName:String):Void
		switch symbolName {
			case IrTypeDescriptors.ENUM_PARAMETERS:
				reachAllProviders(enumParamsOpId);
			case IrTypeDescriptors.ENUM_CREATE:
				reachAllProviders(enumCreateOpId);
			case IrTypeDescriptors.CLASS_CREATE:
				reachAllProviders(reflectConstructOpId);
			case IrTypeDescriptors.CLASS_CREATE_EMPTY:
				reachAllProviders(reflectConstructEmptyOpId);
			case IrTypeDescriptors.IS_INSTANCE:
				addDynamicOp(dynamicTestOpId);
			default:
		}

	function ensureProviders():Void {
		if (providers != null)
			return;
		var byOp = new SymbolMap<Map<Int, Array<IrSymbol>>>(),
			byBase = new SymbolMap<Array<IrSymbol>>();
		function add(operation:String, typeId:Int, sym:IrSymbol):Void {
			var opId = SymbolTable.intern(operation);
			addProviderOp(byOp, opId, typeId, sym);
			var baseOp = IrProviders.base(operation);
			var baseId = baseOp == operation ? opId : SymbolTable.intern(baseOp);
			if (baseOp != operation)
				addProviderOp(byOp, baseId, typeId, sym);
			var list = byBase.get(baseId);
			if (list == null)
				byBase.set(baseId, list = []);
			list.push(sym);
		}
		for (_ => ir in readyIr)
			switch ir.provides {
				case Serves(type, operation):
					add(operation, IrTypeIds.id(type), ir.symbol);
				case None:
			}
		for (symId => fn in deferredTyped) {
			var row = generator.providerRowOf(fn);
			if (row != null)
				add(row.operation, IrTypeIds.id(row.subject), IrSymbol.ofSymbol(symId));
		}
		for (symId => fn in headers) {
			var row = generator.providerRowOf(fn);
			if (row != null)
				add(row.operation, IrTypeIds.id(row.subject), IrSymbol.ofSymbol(symId));
		}
		providers = byOp;
		providersByBaseOp = byBase;
	}

	static function addProviderOp(byOp:SymbolMap<Map<Int, Array<IrSymbol>>>, opId:SymbolId, typeId:Int,
			sym:IrSymbol):Void {
		var byType = byOp.get(opId);
		if (byType == null)
			byOp.set(opId, byType = []);
		var served = byType.get(typeId);
		if (served == null)
			byType.set(typeId, served = []);
		served.push(sym);
	}

	function reachAllProviders(baseOpId:SymbolId):Void {
		ensureProviders();
		var byBase = providersByBaseOp;
		var list = byBase == null ? null : byBase.get(baseOpId);
		if (list != null)
			for (sym in list)
				reachSym(sym.symbolId());
	}

	function addDynamicOp(opId:SymbolId):Void {
		if (dynamicOps.exists(opId))
			return;
		dynamicOps.set(opId, true);
		ensureProviders();
		var byOp = providers;
		var byType = byOp == null ? null : byOp.get(opId);
		if (byType == null)
			return;
		for (tid in walk.created.keys()) {
			var served = byType.get(tid);
			if (served != null)
				for (provider in served)
					reachSym(provider.symbolId());
		}
		for (tid in createdTypes.keys()) {
			var served = byType.get(tid);
			if (served != null)
				for (provider in served)
					reachSym(provider.symbolId());
		}
	}

	function matchTypeAgainstDynamicOps(tid:Int):Void {
		if (dynamicOps.isEmpty())
			return;
		ensureProviders();
		var byOp = providers;
		if (byOp == null)
			return;
		for (opId in dynamicOps.keys()) {
			var byType = byOp.get(opId);
			var served = byType == null ? null : byType.get(tid);
			if (served != null)
				for (provider in served)
					reachSym(provider.symbolId());
		}
	}

	function enumHelper(symbol:IrSymbol):Void {
		var requested = IrEnumDynamicDispatch.helperType(symbol);
		if (requested == null || hasCandidate(symbol.symbolId()))
			return;
		var isBox = symbol.hasFlag(IrSymbol.FLAG_ENUM_DYNAMIC_BOX),
			opId = isBox ? boxDynamicOpId : viewDynamicOpId,
			tid = IrTypeIds.id(requested);
		createTypeId(tid);
		ensureProviders();
		var byOp = providers;
		var byType = byOp == null ? null : byOp.get(opId);
		var served = byType == null ? null : byType.get(tid);
		if (served != null)
			for (provider in served)
				reachSym(provider.symbolId());
	}

	inline function dispatcherSite(symbol:IrSymbol):Void
		switch symbol.request {
			case TypedDispatch(contract, method):
				addSite(contract, method, true);
			default:
		}

	function methodReferenceSite(symbol:IrSymbol):Void {
		var ref = IrMethodReferences.of(symbol.name);
		if (ref == null)
			return;
		var owner = ref.owner, member = ref.member;
		if (index.object(owner) != null)
			addSite(owner, member, false);
		else if (index.interfaceOf(owner) != null)
			addSite(owner, member, true);
		if (hasGenericOwnerSpecializations(owner))
			followErasedGeneric(owner, "call", member);
	}

	function hasGenericOwnerSpecializations(owner:String):Bool {
		var known = specializedOrigins;
		if (known == null) {
			known = [for (origin in facts.genericOwnerOrigins) origin => true];
			specializedOrigins = known;
		}
		return known.exists(owner);
	}

	function derivedFrom(owner:String):Array<IrObject> {
		var known = derivedByOrigin;
		if (known == null) {
			known = [];
			for (object in index.objects()) {
				if (object.isValue)
					continue;
				var current:Null<IrObject> = object;
				while (current != null) {
					var origin = facts.genericOwnerOrigin(current.name), derived = known.get(origin);
					if (derived == null)
						known.set(origin, derived = []);
					if (derived.length == 0 || derived[derived.length - 1] != object)
						derived.push(object);
					current = current.base == null ? null : objectTable.get(current.base);
				}
			}
			derivedByOrigin = known;
		}
		return known.get(owner) ?? [];
	}

	function followErasedGeneric(owner:String, op:String, member:String):Void {
		var key = owner + "\u0001" + op + "\u0001" + member;
		if (erasedProcessed.exists(key))
			return;
		erasedProcessed.set(key, true);
		for (object in derivedFrom(owner)) {
			if (op == "call") {
				if (index.findMethodSymbol(object.name, member) != null) {
					createClass(object.name);
					addSite(object.name, member, false);
				}
			} else if (IrGenericOwnerErasure.findField(object, member, objectTable) != null)
				createClass(object.name);
		}
	}

	function recordSite(typeId:SymbolId, method:String):Bool {
		var methods = sitesByType.get(typeId);
		if (methods == null) {
			sitesByType.set(typeId, [method]);
			return true;
		}
		if (methods.indexOf(method) >= 0)
			return false;
		methods.push(method);
		return true;
	}

	function addSite(typeName:String, method:String, isInterface:Bool):Void {
		var typeId = SymbolTable.intern(typeName);
		if (!recordSite(typeId, method))
			return;
		var list:std.collections.ReadonlyArray<IrObject> = isInterface ? index.implementorsOfById(typeId)
			: index.subtypesOfById(typeId);
		for (candidate in list) {
			var candId = SymbolTable.known(candidate.name);
			if (!candId.isNone() && isClassCreated(candId)) {
				var found = index.findMethodSymbol(candidate.name, method);
				if (found != null)
					reachSym(found.symbolId());
			}
		}
	}

	function constructClass(name:String):Void {
		followName(name + ".new");
		followName(name + ".__init__");
		createClass(name);
	}

	function createClass(name:String):Void {
		var current = SymbolTable.intern(name),
			bases = index.objectBaseIds();
		while (!current.isNone() && !isClassCreated(current)) {
			createdClasses.set(current, true);
			var curName = current.name();
			var tid = IrTypeIds.id(Obj(current));
			if (!isTypeCreated(tid)) {
				createdTypes.set(tid, true);
				matchTypeAgainstDynamicOps(tid);
			}
			expandCreatedClass(current, curName);
			var object = index.objectById(current);
			if (object == null)
				break;
			for (field in object.fields)
				createIrType(IrTypeTools.valueType(field.type));
			var base = bases.get(current);
			current = base != null ? base : SymbolId.NONE;
		}
	}

	function expandCreatedClass(id:SymbolId, name:String):Void {
		var bases = index.objectBaseIds(),
			obj = index.objectById(id),
			cur = id,
			isExc = false;
		while (!cur.isNone()) {
			if (cur == exceptionId)
				isExc = true;
			var calledMethods = sitesByType.get(cur);
			if (calledMethods != null)
				for (method in calledMethods) {
					var found = index.findMethodSymbol(name, method);
					if (found != null)
						reachSym(found.symbolId());
				}
			var curObj = index.objectById(cur);
			if (curObj != null && curObj.interfaces.length > 0) {
				var seenIfaces:Null<SymbolMap<Bool>> = null,
					ifaceStack:Array<SymbolId> = [];
				for (iface in curObj.interfaces) {
					var ifaceId = SymbolTable.known(iface);
					if (!ifaceId.isNone())
						ifaceStack.push(ifaceId);
				}
				while (ifaceStack.length > 0) {
					var ifaceId = ifaceStack.pop();
					if (ifaceId == null)
						break;
					if (seenIfaces != null && seenIfaces.exists(ifaceId))
						continue;
					if (seenIfaces == null)
						seenIfaces = new SymbolMap<Bool>();
					seenIfaces.set(ifaceId, true);
					var ifaceMethods = sitesByType.get(ifaceId);
					if (ifaceMethods != null)
						for (method in ifaceMethods) {
							var found = index.findMethodSymbol(name, method);
							if (found != null)
								reachSym(found.symbolId());
						}
					var ifaceDecl = index.interfaceById(ifaceId);
					if (ifaceDecl != null)
						for (baseIface in ifaceDecl.bases) {
							var baseId = SymbolTable.known(baseIface);
							if (!baseId.isNone() && !seenIfaces.exists(baseId))
								ifaceStack.push(baseId);
						}
				}
			}
			var base = bases.get(cur);
			cur = base != null ? base : SymbolId.NONE;
		}
		if (stringUsed || isExc) {
			var strMethod = index.findMethodSymbol(name, "__string");
			if (strMethod != null)
				reachSym(strMethod.symbolId());
		}
		if (obj != null && facts.observableClassFieldCount(name) != null) {
			followName(StdlibNames.CREATE_OBSERVABLE_SOURCE);
			followName(StdlibNames.RECORD_OBSERVABLE_READ);
		}
	}

	inline function createTypeId(id:Int):Void
		if (id >= IrTypeIds.SIMPLE_COUNT && !isTypeCreated(id))
			createIrType(IrTypeIds.type(id));

	function createIrType(type:IrType):Void
		switch type {
			case Obj(name):
				if (!isClassCreated(name))
					createClass(name.name());
			case Enum(name), EnumTag(name):
				if (!createdEnums.exists(name)) {
					createdEnums.set(name, true);
					var enumTid = IrTypeIds.id(Enum(name));
					if (!isTypeCreated(enumTid)) {
						createdTypes.set(enumTid, true);
						matchTypeAgainstDynamicOps(enumTid);
					}
					var tagTid = IrTypeIds.id(EnumTag(name));
					if (!isTypeCreated(tagTid)) {
						createdTypes.set(tagTid, true);
						matchTypeAgainstDynamicOps(tagTid);
					}
				}
			case Array(element), Nullable(element), Iterator(element):
				createIrType(element);
			case Function(arguments, result):
				for (argument in arguments)
					createIrType(argument);
				createIrType(result);
			default:
		}

	function anyObservableObject():Bool {
		if (!anyObservableObjectChecked) {
			anyObservableObjectChecked = true;
			for (object in index.objects()) {
				for (field in object.fields)
					if (field.name == "$haxeonObservableState") {
						hasAnyObservableObject = true;
						break;
					}
				if (hasAnyObservableObject)
					break;
			}
		}
		return hasAnyObservableObject;
	}

	static function isArrayIndexStringNative(name:String):Bool
		return name == "__array_check_cast" || name == "__array_set_any" || name == "__array_push_any"
			|| name == "__array_unshift_any" || name == "__array_insert_any" || name == "__array_concat_any";

	static function reflectsMethods(symbol:String):Bool
		return switch symbol {
			case "__reflect_field", "__reflect_object_field", "__reflect_has_field", "__reflect_field_name",
				"__reflect_object_field_name", "__reflect_field_count", "__reflect_object_field_count",
				"__type_class_create", "__type_class_create_empty": true;
			default: false;
		};

	static function writesReflectedFields(symbol:String):Bool
		return symbol == "__reflect_set_field" || symbol == "__reflect_delete_field"
			|| symbol == "__reflect_object_set_field" || symbol == "__reflect_object_delete_field";
}
