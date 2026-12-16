package compiler.semantic;

import portable.Collector;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.QualifiedName;
import compiler.core.NameMarker;
import compiler.syntax.Ast;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstFunctions;
import compiler.compilation.CompilationContext;
import compiler.modules.ModuleState;
import compiler.core.CancellationToken;
import compiler.semantic.Invalidation.InvalidatedArtifact;
import compiler.semantic.Invalidation.InvalidationKind;
import compiler.semantic.Invalidation.InvalidationReason;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationFacts.UnitCheck;
import compiler.semantic.ProgramNames.ModuleNames;
import compiler.semantic.ProgramNames.ProgramNameIndex;

private typedef CanonicalModuleJob = {
	final name:String;
	final ast:AstProgram;
	final importedTypes:Map<String, String>;
	final packageTypes:Null<Array<Map<String, String>>>;
	final weight:Int;
	final leftOut:Array<compiler.semantic.TargetOnly.LeftOutDeclaration>;
}

private typedef CanonicalModuleResult = {
	final scope:String;
	final aliases:Array<compiler.syntax.Ast.AstTypeAlias>;
	final enums:Array<compiler.syntax.Ast.AstEnum>;
	final abstracts:Array<compiler.syntax.Ast.AstAbstract>;
	final interfaces:Array<compiler.syntax.Ast.AstInterface>;
	final classes:Array<AstClass>;
	final functions:Array<AstFunction>;
	final programFunctions:Array<AstFunction>;
	final namespaceUses:Array<AliasTable.ModuleNamespaceUse>;
	final constructors:Array<String>;
	final generated:Null<Map<String, Bool>>;
}

typedef AssemblyModuleSlice = {
	final aliasStart:Int;
	final aliasCount:Int;
	final enumStart:Int;
	final enumCount:Int;
	final abstractStart:Int;
	final abstractCount:Int;
	final interfaceStart:Int;
	final interfaceCount:Int;
	final classStart:Int;
	final classCount:Int;
	final fnStart:Int;
	final fnCount:Int;
	final programFnStart:Int;
	final programFnCount:Int;
}

typedef ImplicitInitConstructor = {
	final name:String;
	final owner:String;
}

/**
 * Snapshot of a non-lazy build's assembled declarations, owners and derived methods, reused on warm body-only edits by
 * patching only the rebuilt module(s) instead of sweeping all modules and re-deriving constructors/accessors/defaults.
 */
typedef AssemblySnapshot = {
	final builtAt:Int;
	final entryModule:String;
	final aliasRevision:Int;
	final moduleOrder:Array<String>;
	final demandRoots:String;
	final staticExtensions:StaticExtensionTable;
	final moduleSlices:Map<String, AssemblyModuleSlice>;
	final functions:Array<AstFunction>;
	final programFunctions:Array<AstFunction>;
	final typeAliases:Array<compiler.syntax.Ast.AstTypeAlias>;
	final enums:Array<compiler.syntax.Ast.AstEnum>;
	final abstracts:Array<compiler.syntax.Ast.AstAbstract>;
	final interfaces:Array<compiler.syntax.Ast.AstInterface>;
	final classes:Array<AstClass>;
	final owners:Map<String, String>;
	final interfaceModules:Map<String, String>;
	final canonicalGeneratedByModule:Map<String, Array<String>>;
	final derived:Array<String>;
	final derivedClasses:Map<String, AstClass>;
	final derivedMethodsByClass:Map<String, Array<AstFunction>>;
	final derivedByModule:Map<String, Array<String>>;
	final derivedStart:Int;
	final defaultCopies:Map<String, String>;
	final defaultUnits:Map<String, String>;
	final keptClasses:Array<String>;
	final implicitInitConstructors:Array<ImplicitInitConstructor>;
}

typedef SemanticAssemblyResult = {
	/** Build-local name resolutions made when printing generic contracts, transferred to the primary typer. */
	var syntaxResolutions:Null<compiler.types.typing.SyntaxResolutions>;

	/** The program's syntax, which typing consumes: a compile that keeps no session lets it go once typed (`releaseSyntax`). */
	var canonicalProgram:AstProgram;

	var functions:Array<AstFunction>;

	/**
	 * Of `functions`, those made from other declarations (an implicit constructor, an interface variable's accessor): the rest are
	 * their modules' own (`ModuleState.canonicalAllFunctions`).
	 */
	final derived:Array<String>;

	final owners:Map<String, String>;
	final generatedByModule:Map<String, Map<String, Bool>>;

	/**
	 * The classes' copies of interface default methods (`InterfaceDefaults`), by name, each with the default it copies
	 * (`Interface.method`): written in the interface's file and typed in a class's terms, they are no part of either module's
	 * semantic index.
	 */
	final defaultCopies:Map<String, String>;

	/**
	 * The interfaces' default methods (`Interface.method`), each with its interface's module: units of that module, checked in the
	 * interface's own terms (`ProgramTyper.checkDefaults`), which no code is made from. One is selected as a body is.
	 */
	final defaultUnits:Map<String, String>;

	/** The module of each interface, by its canonical name. */
	final interfaceModules:Map<String, String>;

	/**
	 * The modules whose semantic snapshot is stale: a function of theirs changed meaning, or their source changed since their last
	 * good build. In a build that indexes semantics, their functions are all typed again.
	 */
	final staleModules:Map<String, Bool>;

	final invalidated:Map<String, Bool>;
	final ?restoredDeclarationsValid:Bool;

	/**
	 * When true, `canonicalProgram` holds only the eagerly parsed/canonicalized modules on a restarted build with no
	 * declaration changes (ADR 0025, F5.2/F5.3c — including 0-file settled restarts where all modules stay lazy), and
	 * `materializeName` / `materializeAll` demand-load remaining restored modules on lookup misses.
	 */
	final ?lazyRestart:Bool;

	final ?materializeName:(SemanticProgram, String) -> Void;
	final ?materializeAll:SemanticProgram->Void;
	final ?materializeProgram:() -> AstProgram;
	final selected:Map<String, Bool>;

	/**
	 * Everything the program reaches, as a fresh build's demand walk does, when an edit can have stopped it reaching a library
	 * body (`DemandedBodies`, whole); null when it cannot have, and the bodies the program had are all still reached.
	 */
	final wholeReach:Null<Map<String, Bool>>;

	/**
	 * With `--check-reuse`, when `wholeReach` is null: everything the program reaches all the same, from which the prune checks that
	 * no body it keeps has stopped being reached (`FrontendCompilation.sweepUnreachedBodies`).
	 */
	final checkedReach:Null<Map<String, Bool>>;
	final invalidations:Array<InvalidatedArtifact>;
	final entryPoint:String;

	/** Where a missing entry point is reported (SessionState.executableEntrySpan). */
	final entrySpan:Null<compiler.core.Source.SourceSpan>;

	/** The canonical names of the declarations whose type is inferred from their own body or initializer. */
	final inferredDeclarations:Map<String, Bool>;

	/** The purity and no-return answers the invalidation was decided against, for the typer to use as they are. */
	final facts:ProgramFacts;

	/** Where each module's `using` and each type's `@:using` find static extensions. */
	final staticExtensions:StaticExtensionTable;

	final aliasSetupMs:Float;
	final canonicalizationMs:Float;
	final contributionReuseMs:Float;
	final contributionRebuildMs:Float;
	final invalidationMs:Float;
	final allocatedBytes:Float;
}

/** Canonicalizes reachable declarations and selects the units to type again: those that read a fact that changed. */
@:nullSafety(Strict)
class SemanticAssembly {
	/** Whether this build is a lazy restart with no changed or selected units (the 0-file degenerate case of `lazyRestart`). */
	public static inline function isSettledLazy(result:SemanticAssemblyResult):Bool
		return result.lazyRestart == true && Maps.isEmpty(result.selected) && Maps.isEmpty(result.staleModules);

	/** Lets the program's syntax go: what the assembly decided about it (owners, selection, invalidation) stays. */
	/**
	 * Releases the bodies of the functions the assembly holds (docs/adr/0038), its own generated ones among them, for a compile
	 * that keeps no session once typing ends. The declarations stay for pruning.
	 */
	public static function releaseBodies(result:SemanticAssemblyResult):Void {
		for (fn in result.functions)
			fn.body.release();
		AstFunctions.releaseBodies(result.canonicalProgram);
	}

	/**
	 * Releases the declaration-level expressions of the declarations the assembly holds once typing ends, so they do not pin the
	 * `syntax` lifetime group's pages through publication.
	 */
	public static function releaseExpressions(result:SemanticAssemblyResult):Void {
		for (fn in result.functions)
			AstFunctions.releaseFunctionExpressions(fn);
		AstFunctions.releaseExpressions(result.canonicalProgram);
	}

	public static function releaseSyntax(result:SemanticAssemblyResult):Void {
		result.functions = [];
		result.canonicalProgram = {
			packageName: null,
			imports: [],
			aliases: [],
			enums: [],
			abstracts: [],
			interfaces: [],
			classes: [],
			functions: []
		};
	}

	/**
	 * Replaces `result` with a minimal summary once `throughTables` finishes on a build that keeps no session:
	 * retains only `entryPoint`, the phase timing floats, and (when `keepInvalidations` is set) `invalidations`.
	 */
	public static function summaryOnly(result:SemanticAssemblyResult,
			keepInvalidations:Bool):SemanticAssemblyResult
		return {
			syntaxResolutions: null,
			canonicalProgram: {
				packageName: null,
				imports: [],
				aliases: [],
				enums: [],
				abstracts: [],
				interfaces: [],
				classes: [],
				functions: []
			},
			functions: [],
			derived: [],
			owners: [],
			generatedByModule: [],
			defaultCopies: [],
			defaultUnits: [],
			interfaceModules: [],
			staleModules: [],
			invalidated: [],
			selected: [],
			wholeReach: null,
			checkedReach: null,
			invalidations: keepInvalidations ? result.invalidations : [],
			entryPoint: result.entryPoint,
			entrySpan: null,
			inferredDeclarations: [],
			facts: {
				pure: [],
				noReturn: [],
				inference: null
			},
			staticExtensions: new StaticExtensionTable([], [], [], "", null, null),
			aliasSetupMs: result.aliasSetupMs,
			canonicalizationMs: result.canonicalizationMs,
			contributionReuseMs: result.contributionReuseMs,
			contributionRebuildMs: result.contributionRebuildMs,
			invalidationMs: result.invalidationMs,
			allocatedBytes: result.allocatedBytes
		};

	/** `lowers`: the build lowers what it types, so what lowering calls is typed with it (`DemandedBodies`). */
	public static function run(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>,
			names:Array<String>, lowers:Bool, refreshUnchangedModules:Bool = true,
			?ensureParsed:Array<ModuleState>->Void):SemanticAssemblyResult {
		var startedAt = Sys.time() * 1000.0;
		var facts = context.state.declarationFacts;
		facts.beginBuild(context.options.checkReuse);
		var syntaxResolutions = new compiler.types.typing.SyntaxResolutions();
		// A session a query store started keeps what typing made of a module the store holds, as if it had typed it.
		var missing:Map<Int, compiler.semantic.DeclarationFacts.UnitReads> = [];
		context.state.storedModules.restore(context.state, names, rollbackModules, missing);
		var allocatedAtStart = Collector.allocatedBytes();
		var contributionReuseMs = 0.0, contributionRebuildMs = 0.0;
		var modules = context.state.modules;
		var functions:Array<AstFunction> = [],
			programFunctions:Array<AstFunction> = [],
			typeAliases:Array<compiler.syntax.Ast.AstTypeAlias> = [],
			enums:Array<compiler.syntax.Ast.AstEnum> = [],
			abstracts:Array<compiler.syntax.Ast.AstAbstract> = [],
			interfaces:Array<compiler.syntax.Ast.AstInterface> = [],
			classes:Array<compiler.syntax.Ast.AstClass> = [],
			owners:Map<String, String> = [],
			interfaceModules:Map<String, String> = [],
			generatedByModule:Map<String, Map<String, Bool>> = [];
		// The names every module sees, kept while the modules give the same (`ProgramNames`).
		var previousNames = context.state.programNames.kept(0),
			programNames = programNames(context, names),
			staticExtensions = programNames.staticExtensions,
			session = context.state,
			scope = context.session,
			lastUnitCheck = scope == null ? null : scope.unitCheck;
		if (session.lastBuild.aliasUniverse != programNames.universe) {
			session.lastBuild.aliasUniverse = programNames.universe;
			session.lastBuild.aliasUniverseRevision = facts.revision;
		}
		var aliasRevision = session.lastBuild.aliasUniverseRevision;
		var universeDigest = aliasUniverseDigest(programNames.universe);
		var sameRestoredUniverse = session.storedModules.sameRestoredUniverse(session, entryModule, universeDigest);
		var canReuseRestoredDeclarations = session.storedModules.canReuseDeclarationsOnRestart(session, names,
			entryModule, context.nativeLayoutTarget(), universeDigest);
		var arriving = moduleSetFacts(session, facts, previousNames, programNames);
		// Whether this build's edits can have stopped the program reaching a library body it reached: a module left, a declaration
		// other than a body changed, a module's static extensions changed, or a changed body names less (below).
		var reachMayDrop = false;
		var previousOrder = previousNames != null ? previousNames.moduleOrder
			: (session.lastBuild.moduleOrder.length > 0 ? session.lastBuild.moduleOrder : null);
		if (previousOrder != null
			&& !(previousNames != null ? previousNames.sameModules(programNames)
			: compiler.compilation.SessionState.sameDependencies(previousOrder, programNames.moduleOrder))) {
			var now:Map<String, Bool> = [for (name in programNames.moduleOrder) name => true];
			for (name in previousOrder)
				if (!now.exists(name))
					reachMayDrop = true;
		}
		var aliasesPreparedAt = Sys.time() * 1000.0;
		var entryPoint = context.state.executableEntryPoint(entryModule);
		var demandRoots = [entryPoint].concat(context.exportedFunctions()).concat(context.rootModules).join("\n");
		function claimStoredModule(name:String, state:ModuleState):Void {
			for (unitName in state.units.all.keys())
				owners.set(unitName, name);
			var outline = state.outline;
			if (outline != null) {
				for (className in outline.classes) {
					session.declarationOwners.claim(className, name);
					if (!owners.exists(className + ".new"))
						owners.set(className + ".new", name);
				}
				for (alias in outline.nameParts.aliases)
					session.declarationOwners.claim(alias.declarationName, name);
				for (priv in outline.nameParts.privateTypes)
					session.declarationOwners.claim(priv, name);
			}
			var moduleDecls = state.typedDeclarations;
			if (moduleDecls != null) {
				for (cls in moduleDecls.classes)
					session.declarationOwners.claim(cls.name, name);
				for (en in moduleDecls.enums)
					session.declarationOwners.claim(en.name, name);
				for (iface in moduleDecls.interfaces) {
					session.declarationOwners.claim(iface.name, name);
					interfaceModules.set(iface.name, name);
				}
			}
		}
		var reuseRestartEligible = !context.options.checkReuse && lowers && !refreshUnchangedModules
			&& !context.livePatching && !context.describesRuntimeAbi() && !context.tolerateUnresolved;
		var canTryLazy = reuseRestartEligible
			&& canReuseRestoredDeclarations && ensureParsed != null && arriving == null
			&& demandRoots == session.lastBuild.demandRoots && !reachMayDrop
			&& !facts.changedInBuild() && (lastUnitCheck == null || lastUnitCheck.pending.length == 0);
		var lazySet:Map<String, Bool> = [];
		if (canTryLazy) {
			for (name in names) {
				var state = modules.get(name);
				if (state == null || state.ast != null)
					continue;
				if (state.canonicalRevision == state.revision
					&& state.canonicalAliasRevision == aliasRevision)
					continue;
				if (state.lastGoodRevision == state.revision && state.outline != null
					&& state.typedDeclarations != null
					&& state.staticExtensionKey() == staticExtensions.keyOfModule(name))
					lazySet.set(name, true);
			}
		}
		var lazyActive = !Maps.isEmpty(lazySet);
		if (ensureParsed != null) {
			var unparsed:Array<ModuleState> = [];
			for (name in names) {
				if (lazySet.exists(name))
					continue;
				var state = modules.get(name);
				if (state == null || state.ast != null)
					continue;
				if (state.canonicalRevision == state.revision
					&& state.canonicalAliasRevision == aliasRevision)
					continue;
				unparsed.push(state);
			}
			if (unparsed.length > 0) {
				ensureParsed(unparsed);
				if (context.options.checkReuse) {
					var freshNames = new ProgramNames(programNames.moduleOrder,
						[for (name in programNames.moduleOrder) {
							var modState = modules.get(name);
							if (modState == null)
								throw new InternalError('Missing module "$name" while checking outline ProgramNames');
							new ModuleNames(name, modState.parsedAst());
						}], modules);
					var difference = programNames.difference(freshNames);
					if (difference != null)
						throw new InternalError('--check-reuse: outline ProgramNames differs from fresh parse in $difference');
				}
			}
		}
		var nameIndex:Null<ProgramNameIndex> = null;
		function requireNameIndex():ProgramNameIndex {
			var idx = nameIndex;
			if (idx == null) {
				idx = programNames.index();
				nameIndex = idx;
			}
			return idx;
		}
		function makeCanonicalJob(name:String, state:ModuleState):CanonicalModuleJob {
			var idx = requireNameIndex();
			var ast = state.parsedAst();
			var importedTypes = followOtherNames(context.moduleAnalyzer.importAliases(ast.imports),
				programNames.otherNameTargets);
			var visiblePackage = ast.packageName,
				packageTypes:Null<Array<Map<String, String>>> = visiblePackage != null
					? idx.visibleTypes(visiblePackage) : null;
			return {
				name: name,
				ast: ast,
				importedTypes: importedTypes,
				packageTypes: packageTypes,
				weight: state.source.text.length,
				leftOut: state.leftOut
			};
		}
		function runCanonicalJobs(batch:Array<CanonicalModuleJob>):Array<Null<CanonicalModuleResult>> {
			var batchResults:Array<Null<CanonicalModuleResult>> = [];
			if (batch.length == 0)
				return batchResults;
			batchResults.resize(batch.length);
			var resolvedIndex:ProgramNameIndex = requireNameIndex();
			var threads = batch.length >= 4 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1) {
				// Schedule largest modules first (LPT) with chunk=1 so big files start early and never form straggler tails.
				var order = [for (index in 0...batch.length) index];
				order.sort((left, right) -> batch[right].weight - batch[left].weight);
				var buildersLock = new sys.thread.Mutex();
				var builders:Array<compiler.syntax.AstBody.AstBodyBuilder> = [];
				compiler.core.Parallel.forEachWith(batch.length, threads, () -> {
					var builder = new compiler.syntax.AstBody.AstBodyBuilder();
					buildersLock.acquire();
					builders.push(builder);
					buildersLock.release();
					builder;
				}, (slot, bodyBuilder) -> {
					var index = order[slot];
					batchResults[index] = canonicalizeModule(batch[index], programNames, resolvedIndex,
						bodyBuilder);
				}, 1);
				for (builder in builders)
					builder.release();
			} else {
				var bodyBuilder = new compiler.syntax.AstBody.AstBodyBuilder();
				for (index in 0...batch.length)
					batchResults[index] = canonicalizeModule(batch[index], programNames, resolvedIndex,
						bodyBuilder);
				bodyBuilder.release();
			}
			return batchResults;
		}
		var missingBeforePrints = false;
		// Pass the cache explicitly. Lazy callbacks can outlive typing and must not capture it.
		function commitCanonicalModule(name:String, state:ModuleState, built:CanonicalModuleResult,
				?resolutions:compiler.types.typing.SyntaxResolutions):Void {
			var arrivingMap = arriving;
			var arrivingNow = arrivingMap != null && arrivingMap.get(name) == true,
				owned = arrivingNow ? null : facts.prints.of(name),
				before = arrivingNow ? null : (owned ?? facts.prints.validationOf(name)),
				previousScope = state.canonicalScope(),
				sameScope = previousScope == built.scope
					&& (state.canonicalAliasRevision == aliasRevision
					|| sameRestoredUniverse && previousScope != "");
			if (before == null)
				missingBeforePrints = true;
			var generated = built.generated;
			state = context.state.writableState(name, rollbackModules);
			state.canonicalRevision = state.revision;
			state.canonicalAliasRevision = aliasRevision;
			state.canonicalAliases = built.aliases;
			state.canonicalEnums = built.enums;
			state.canonicalAbstracts = built.abstracts;
			state.canonicalInterfaces = built.interfaces;
			state.canonicalClasses = built.classes;
			state.canonicalConstructors = built.constructors;
			state.canonicalAllFunctions = built.functions;
			state.canonicalNamespaceUses = built.namespaceUses;
			state.canonicalProgramFunctions = built.programFunctions;
			state.canonicalGeneratedFunctions = generated == null
				? [] : [for (functionName in generated.keys()) functionName];
			var currentSession = context.session;
			if (currentSession != null) {
				if (context.options.checkReuse || !sameRestoredUniverse || owned == null
					|| state.lastGoodRevision != state.revision) {
					var update = DeclarationPrints.update(facts, before, canonicalContribution(state), sameScope,
						state.source, resolutions);
					facts.prints.set(name, update.prints);
					if (update.changed && before != null)
						reachMayDrop = true;
				}
				currentSession.moduleRecord(state).canonicalScope = built.scope;
			}
		}
		var jobs:Array<CanonicalModuleJob> = [],
			jobIndexForName:Array<Int> = [],
			rebuiltIndices:Array<Int> = [];
		jobIndexForName.resize(names.length);
		var rebuildPrepStartedAt = Sys.time() * 1000.0;
		for (i in 0...names.length) {
			var name = names[i];
			if (token != null)
				token.check();
			if (lazySet.exists(name)) {
				jobIndexForName[i] = -1;
				continue;
			}
			var state = modules.get(name);
			if (state == null) {
				jobIndexForName[i] = -1;
				continue;
			}
			if (state.canonicalRevision == state.revision
				&& state.canonicalAliasRevision == aliasRevision) {
				jobIndexForName[i] = -1;
				continue;
			}
			jobIndexForName[i] = jobs.length;
			rebuiltIndices.push(i);
			jobs.push(makeCanonicalJob(name, state));
		}
		var results = runCanonicalJobs(jobs);
		if (jobs.length > 0)
			contributionRebuildMs += Sys.time() * 1000.0 - rebuildPrepStartedAt;
		// Commit eager canonical modules first so DeclarationPrints updates are visible before deciding whether to stay lazy.
		for (i in 0...names.length) {
			var name = names[i];
			if (token != null)
				token.check();
			if (lazySet.exists(name))
				continue;
			var state = modules.get(name);
			if (state == null)
				continue;
			var jobIndex = jobIndexForName[i];
			if (jobIndex >= 0) {
				var built = results[jobIndex];
				if (built != null)
					commitCanonicalModule(name, state, built, syntaxResolutions);
			}
		}
		// Decide whether we can stay lazy: no declaration fact changed, no reach drop, and all eager modules have
		// restored prints and unchanged static extensions.
		var stayLazy = lazyActive && !missingBeforePrints && facts.declarationsChangedAt < facts.buildRevision
			&& !reachMayDrop;
		if (stayLazy && lowers) {
			var anyEagerStaticInit = false,
				dynamicMethodCount = 0;
			for (name in names) {
				var state = modules.get(name);
				if (state == null)
					continue;
				if (state.units.anyPending()) {
					stayLazy = false;
					break;
				}
				var keptDecls = state.lastGoodRevision == state.revision ? state.typedDeclarations : null;
				if (keptDecls != null) {
					if (compiler.compilation.FrontendTypingPhase.hasMissingBootIr(context.state, keptDecls.classes)) {
						stayLazy = false;
						break;
					}
					dynamicMethodCount +=
						compiler.compilation.FrontendTypingPhase.countDynamicMethods(keptDecls.classes);
				} else if (!lazySet.exists(name) && !anyEagerStaticInit) {
					if (state.typedDeclarations != null
						&& compiler.compilation.FrontendTypingPhase
						.hasAnyStaticInitializer(state.typedDeclarations.classes))
						anyEagerStaticInit = true;
					else if (state.canonicalClasses != null)
						for (cls in state.canonicalClasses) {
							for (field in cls.fields)
								if (field.isStatic && !field.isInline && field.initializer != null) {
									anyEagerStaticInit = true;
									break;
								}
							if (!anyEagerStaticInit)
								for (method in cls.methods)
									if (method.isStatic && method.isDynamic == true) {
										anyEagerStaticInit = true;
										break;
									}
							if (anyEagerStaticInit)
								break;
						}
				}
			}
			if (stayLazy && dynamicMethodCount > 0
				&& compiler.compilation.FrontendTypingPhase.hasMissingDynamicMethodCount(context.state,
				dynamicMethodCount))
				stayLazy = false;
			if (stayLazy && anyEagerStaticInit)
				for (name in names)
					if (lazySet.exists(name)) {
						var state = modules.get(name);
						var decls = state != null && state.lastGoodRevision == state.revision
							? state.typedDeclarations : null;
						if (decls != null
							&& compiler.compilation.FrontendTypingPhase.hasStrippedStaticInitializers(decls.classes)) {
							stayLazy = false;
							break;
						}
					}
		}
		if (stayLazy)
			for (name in names)
				if (!lazySet.exists(name)) {
					var state = modules.get(name);
					if (state != null && state.staticExtensionKey() != ""
						&& state.staticExtensionKey() != staticExtensions.keyOfModule(name)) {
						stayLazy = false;
						break;
					}
				}
		// Materialize any lazy module whose class/interface is inherited by an eager class so derived methods are exact.
		if (stayLazy) {
			var depQueue:Array<String> = [];
			function enqueueType(type:Null<AstType>):Void
				switch type {
					case NamedType(target) | AppliedType(target, _):
						var targetMod = programNames.declarationModule(target);
						if (targetMod != null && lazySet.exists(targetMod))
							depQueue.push(targetMod);
					default:
				}
			for (name in names) {
				if (lazySet.exists(name))
					continue;
				var state = modules.get(name);
				if (state == null)
					continue;
				for (cls in state.canonicalClasses) {
					enqueueType(cls.base);
					for (iface in cls.interfaces)
						enqueueType(iface);
				}
			}
			while (depQueue.length > 0) {
				var depMod = depQueue.pop();
				if (depMod == null || !lazySet.exists(depMod))
					continue;
				lazySet.remove(depMod);
				var depState = modules.get(depMod);
				if (depState == null)
					continue;
				var parseFn = ensureParsed;
				if (depState.ast == null && parseFn != null) {
					parseFn([depState]);
					depState = modules.get(depMod);
					if (depState == null)
						continue;
				}
				var depBuilt = canonicalizeModule(makeCanonicalJob(depMod, depState), programNames,
					requireNameIndex());
				commitCanonicalModule(depMod, depState, depBuilt, syntaxResolutions);
				for (cls in depBuilt.classes) {
					enqueueType(cls.base);
					for (iface in cls.interfaces)
						enqueueType(iface);
				}
				for (iface in depBuilt.interfaces)
					for (base in iface.bases)
						enqueueType(base);
			}
			if (Maps.isEmpty(lazySet))
				stayLazy = false;
		}
		// If we cannot stay lazy, eagerly parse and canonicalize all remaining lazy modules and proceed on the eager path.
		function materializeAllEager():Void {
			if (Maps.isEmpty(lazySet))
				return;
			var remainingNames = [for (name in names) if (lazySet.exists(name)) name];
			lazySet.clear();
			var parseFn = ensureParsed;
			if (parseFn != null) {
				var unparsedRemaining:Array<ModuleState> = [];
				for (name in remainingNames) {
					var state = modules.get(name);
					if (state != null && state.ast == null)
						unparsedRemaining.push(state);
				}
				if (unparsedRemaining.length > 0)
					parseFn(unparsedRemaining);
			}
			var fallbackStartedAt = Sys.time() * 1000.0;
			var extraJobs:Array<CanonicalModuleJob> = [];
			for (name in remainingNames) {
				var state = modules.get(name);
				if (state != null)
					extraJobs.push(makeCanonicalJob(name, state));
			}
			var extraResults = runCanonicalJobs(extraJobs);
			for (idx in 0...extraJobs.length) {
				var name = extraJobs[idx].name;
				var state = modules.get(name);
				var built = extraResults[idx];
				if (state != null && built != null)
					commitCanonicalModule(name, state, built, syntaxResolutions);
			}
			contributionRebuildMs += Sys.time() * 1000.0 - fallbackStartedAt;
		}
		if (lazyActive && !stayLazy) {
			materializeAllEager();
			lazyActive = false;
		}
		var moduleSlices:Map<String, AssemblyModuleSlice> = [];
		function collectContributions():Void {
			functions = [];
			programFunctions = [];
			typeAliases = [];
			enums = [];
			abstracts = [];
			interfaces = [];
			classes = [];
			owners = [];
			interfaceModules = [];
			generatedByModule = [];
			moduleSlices = [];
			for (i in 0...names.length) {
				var name = names[i];
				var contributionStartedAt = Sys.time() * 1000.0;
				var cancelToken = token;
				if (cancelToken != null)
					cancelToken.check();
				var state = modules.get(name);
				if (state == null)
					continue;
				if (stayLazy && lazySet.exists(name)) {
					claimStoredModule(name, state);
					contributionReuseMs += Sys.time() * 1000.0 - contributionStartedAt;
					continue;
				}
				var aliasStart = typeAliases.length,
					enumStart = enums.length,
					abstractStart = abstracts.length,
					interfaceStart = interfaces.length,
					classStart = classes.length,
					fnStart = functions.length,
					programFnStart = programFunctions.length;
				for (value in state.canonicalAliases)
					typeAliases.push(value);
				for (value in state.canonicalEnums)
					enums.push(value);
				for (value in state.canonicalAbstracts)
					abstracts.push(value);
				for (value in state.canonicalInterfaces) {
					interfaces.push(value);
					interfaceModules.set(value.name, name);
				}
				for (value in state.canonicalClasses) {
					classes.push(value);
					var hasNew = false;
					for (method in value.methods)
						if (method.name == "new") {
							hasNew = true;
							break;
						}
					if (!hasNew || jobIndexForName[i] >= 0)
						owners.set(value.name + ".new", name);
				}
				for (fn in state.canonicalAllFunctions) {
					functions.push(fn);
					owners.set(fn.name, name);
				}
				for (fn in state.canonicalProgramFunctions)
					programFunctions.push(fn);
				if (state.canonicalGeneratedFunctions.length > 0)
					generatedByModule.set(name,
						[for (functionName in state.canonicalGeneratedFunctions) functionName => true]);
				moduleSlices.set(name, {
					aliasStart: aliasStart,
					aliasCount: state.canonicalAliases.length,
					enumStart: enumStart,
					enumCount: state.canonicalEnums.length,
					abstractStart: abstractStart,
					abstractCount: state.canonicalAbstracts.length,
					interfaceStart: interfaceStart,
					interfaceCount: state.canonicalInterfaces.length,
					classStart: classStart,
					classCount: state.canonicalClasses.length,
					fnStart: fnStart,
					fnCount: state.canonicalAllFunctions.length,
					programFnStart: programFnStart,
					programFnCount: state.canonicalProgramFunctions.length
				});
				if (jobIndexForName[i] < 0) {
					var arrivingMap = arriving;
					if (arrivingMap != null && arrivingMap.get(name) == true)
						facts.prints.set(name,
							DeclarationPrints.update(facts, null, canonicalContribution(state), false,
							state.source, syntaxResolutions).prints);
					else if (context.session != null && facts.prints.stale(name)) {
						// A rollback restored the prints these declarations gave, after a build not taken printed others: printed
						// again, they give the facts their dependencies back. Made of these declarations, the prints keep every body's.
						var held = facts.prints.of(name);
						facts.prints.set(name,
							DeclarationPrints.update(facts, held, canonicalContribution(state), held != null,
							state.source, syntaxResolutions).prints);
					}
					contributionReuseMs += Sys.time() * 1000.0 - contributionStartedAt;
				} else
					contributionRebuildMs += Sys.time() * 1000.0 - contributionStartedAt;
			}
		}
		var prevSnap = context.session == null ? null : context.session.assemblySnapshot;
		var canReuseSnap = prevSnap != null && !stayLazy && !lazyActive && arriving == null && !missingBeforePrints
			&& facts.declarationsChangedAt <= prevSnap.builtAt
			&& prevSnap.entryModule == entryModule
			&& prevSnap.aliasRevision == aliasRevision
			&& compiler.compilation.SessionState.sameDependencies(prevSnap.moduleOrder, names);
		if (canReuseSnap && prevSnap != null) {
			for (idx in rebuiltIndices) {
				var name = names[idx],
					state = modules.get(name),
					slice = prevSnap.moduleSlices.get(name);
				if (state == null || slice == null) {
					canReuseSnap = false;
					break;
				}
				// An interface default method's body is copied into implementing classes by InterfaceDefaults.add.
				var hasInterfaceDefault = false;
				for (iface in state.canonicalInterfaces)
					for (method in iface.methods)
						if (method.isDefault == true) {
							hasInterfaceDefault = true;
							break;
						}
				if (hasInterfaceDefault
					|| state.canonicalAliases.length != slice.aliasCount
					|| state.canonicalEnums.length != slice.enumCount
					|| state.canonicalAbstracts.length != slice.abstractCount
					|| state.canonicalInterfaces.length != slice.interfaceCount
					|| state.canonicalClasses.length != slice.classCount
					|| state.canonicalAllFunctions.length != slice.fnCount
					|| state.canonicalProgramFunctions.length != slice.programFnCount) {
					canReuseSnap = false;
					break;
				}
				for (j in 0...slice.classCount)
					if (state.canonicalClasses[j].name != prevSnap.classes[slice.classStart + j].name) {
						canReuseSnap = false;
						break;
					}
				if (!canReuseSnap)
					break;
				for (fn in state.canonicalAllFunctions)
					if (prevSnap.owners.get(fn.name) != name) {
						canReuseSnap = false;
						break;
					}
				if (!canReuseSnap)
					break;
				var prevGen = prevSnap.canonicalGeneratedByModule.get(name);
				if (state.canonicalGeneratedFunctions.length == 0) {
					if (prevGen != null) {
						canReuseSnap = false;
						break;
					}
				} else if (prevGen == null) {
					canReuseSnap = false;
					break;
				} else if (prevGen.length != state.canonicalGeneratedFunctions.length) {
					canReuseSnap = false;
					break;
				} else {
					var sameGen = true;
					for (j in 0...prevGen.length)
						if (prevGen[j] != state.canonicalGeneratedFunctions[j]) {
							sameGen = false;
							break;
						}
					if (!sameGen) {
						var prevGenSet:Map<String, Bool> = [for (genName in prevGen) genName => true];
						for (genName in state.canonicalGeneratedFunctions)
							if (!prevGenSet.exists(genName)) {
								canReuseSnap = false;
								break;
							}
					}
					if (!canReuseSnap)
						break;
				}
			}
		}

		var derived:Array<String> = [],
			derivedClasses:Map<String, AstClass> = [],
			derivedMethodsByClass:Map<String, Array<AstFunction>> = [],
			derivedByModule:Map<String, Array<String>> = [],
			derivedStart = 0,
			defaultCopies:Map<String, String> = [],
			defaultUnits:Map<String, String> = [],
			keptClasses:Array<String> = [],
			implicitInitConstructors:Array<ImplicitInitConstructor> = [],
			canonicalizedAt = 0.0;

		function recordDerived(className:String, method:AstFunction, qualified:String, ownerMod:Null<String>):Void {
			var classList = derivedMethodsByClass.get(className);
			if (classList == null) {
				classList = [];
				derivedMethodsByClass.set(className, classList);
			}
			classList.push(method);
			if (ownerMod != null) {
				var modList = derivedByModule.get(ownerMod);
				if (modList == null) {
					modList = [];
					derivedByModule.set(ownerMod, modList);
				}
				modList.push(qualified);
			}
		}

		function indexClassMetadata():Void {
			keptClasses = [];
			implicitInitConstructors = [];
			for (classDecl in classes) {
				if (DemandedBodies.kept(classDecl.metadata))
					keptClasses.push(classDecl.name);
				var declaredConstructor = false;
				for (method in classDecl.methods)
					if (method.name == "new") {
						declaredConstructor = true;
						break;
					}
				if (!declaredConstructor && classDecl.isStruct == true
					&& ImplicitConstructors.hasInstanceInitializers(classDecl)) {
					var constructorName = classDecl.name + ".new";
					var owner = owners.get(constructorName);
					if (owner != null) {
						var resolvedOwner:String = owner;
						implicitInitConstructors.push({name: constructorName, owner: resolvedOwner});
					}
				}
			}
		}

		var canonicalGeneratedByModule:Map<String, Array<String>> = [];
		if (canReuseSnap && prevSnap != null) {
			var reuseStartedAt = Sys.time() * 1000.0;
			functions = prevSnap.functions;
			programFunctions = prevSnap.programFunctions;
			typeAliases = prevSnap.typeAliases;
			enums = prevSnap.enums;
			abstracts = prevSnap.abstracts;
			interfaces = prevSnap.interfaces;
			classes = prevSnap.classes;
			owners = prevSnap.owners.copy();
			interfaceModules = prevSnap.interfaceModules;
			canonicalGeneratedByModule = prevSnap.canonicalGeneratedByModule;
			generatedByModule = [];
			for (mod => genNames in canonicalGeneratedByModule)
				generatedByModule.set(mod, [for (genName in genNames) genName => true]);
			moduleSlices = prevSnap.moduleSlices;
			derived = prevSnap.derived;
			derivedClasses = prevSnap.derivedClasses;
			derivedMethodsByClass = prevSnap.derivedMethodsByClass;
			derivedByModule = prevSnap.derivedByModule;
			derivedStart = prevSnap.derivedStart;
			defaultCopies = prevSnap.defaultCopies;
			defaultUnits = prevSnap.defaultUnits;
			keptClasses = prevSnap.keptClasses;
			implicitInitConstructors = prevSnap.implicitInitConstructors;
			for (idx in rebuiltIndices) {
				var name = names[idx],
					state = modules.get(name),
					slice = prevSnap.moduleSlices.get(name);
				if (state == null || slice == null)
					continue;
				if (slice.aliasCount > 0) {
					if (typeAliases == prevSnap.typeAliases)
						typeAliases = prevSnap.typeAliases.copy();
					for (j in 0...slice.aliasCount)
						typeAliases[slice.aliasStart + j] = state.canonicalAliases[j];
				}
				if (slice.enumCount > 0) {
					if (enums == prevSnap.enums)
						enums = prevSnap.enums.copy();
					for (j in 0...slice.enumCount)
						enums[slice.enumStart + j] = state.canonicalEnums[j];
				}
				if (slice.abstractCount > 0) {
					if (abstracts == prevSnap.abstracts)
						abstracts = prevSnap.abstracts.copy();
					for (j in 0...slice.abstractCount)
						abstracts[slice.abstractStart + j] = state.canonicalAbstracts[j];
				}
				if (slice.interfaceCount > 0) {
					if (interfaces == prevSnap.interfaces)
						interfaces = prevSnap.interfaces.copy();
					for (j in 0...slice.interfaceCount)
						interfaces[slice.interfaceStart + j] = state.canonicalInterfaces[j];
				}
				if (slice.classCount > 0) {
					if (classes == prevSnap.classes)
						classes = prevSnap.classes.copy();
					for (j in 0...slice.classCount) {
						var cls = state.canonicalClasses[j];
						var extra = prevSnap.derivedMethodsByClass.get(cls.name);
						if (extra != null) {
							cls = InterfaceFieldAccessors.withMethods(cls, extra);
							if (derivedClasses == prevSnap.derivedClasses)
								derivedClasses = prevSnap.derivedClasses.copy();
							derivedClasses.set(cls.name, cls);
						}
						classes[slice.classStart + j] = cls;
					}
				}
				if (slice.fnCount > 0) {
					if (functions == prevSnap.functions)
						functions = prevSnap.functions.copy();
					for (j in 0...slice.fnCount)
						functions[slice.fnStart + j] = state.canonicalAllFunctions[j];
				}
				if (slice.programFnCount > 0) {
					if (programFunctions == prevSnap.programFunctions)
						programFunctions = prevSnap.programFunctions.copy();
					for (j in 0...slice.programFnCount)
						programFunctions[slice.programFnStart + j] = state.canonicalProgramFunctions[j];
				}
			}
			var nowMs = Sys.time() * 1000.0;
			contributionReuseMs += nowMs - reuseStartedAt;
			canonicalizedAt = nowMs;
		} else {
			collectContributions();

			// A newly matching typedef can change a structural codec even when its caller never names the typedef.
			var previousSemantic = context.state.semanticProgram;
			if (previousSemantic != null && !previousSemantic.isLazy) {
				var previousAliases = previousSemantic.program.aliases;
				var sameAliases = previousAliases.length == typeAliases.length;
				if (sameAliases)
					for (index in 0...typeAliases.length)
						if (previousAliases[index] != typeAliases[index]) {
							sameAliases = false;
							break;
						}
				if (!sameAliases) {
					var before:Null<Map<String, Array<AstTypeAlias>>> = null;
					var after:Null<Map<String, Array<AstTypeAlias>>> = null;
					facts.forEach(FactAspect.WireAliases, (id, key) -> {
						var beforeMap = before;
						if (beforeMap == null) {
							beforeMap = compiler.types.DeclarationIndex.indexWireAliases(previousAliases);
							before = beforeMap;
						}
						var afterMap = after;
						if (afterMap == null) {
							afterMap = compiler.types.DeclarationIndex.indexWireAliases(typeAliases);
							after = afterMap;
						}
						var left = beforeMap.get(key) ?? [], right = afterMap.get(key) ?? [];
						if (left.length != right.length) {
							facts.changed(id);
							return;
						}
						for (index in 0...right.length)
							if (left[index].name != right[index].name) {
								facts.changed(id);
								return;
							}
					});
				}
			}

			canonicalizedAt = Sys.time() * 1000.0;
			for (module => lambdaNames in generatedByModule) {
				var list:Array<String> = [];
				for (lambdaName in lambdaNames.keys()) {
					owners.set(lambdaName, module);
					list.push(lambdaName);
				}
				canonicalGeneratedByModule.set(module, list);
			}
			// A class without a constructor has its base class's: give it one, so it is typed, tracked and invalidated like any other.
			// Its signature is its base constructor's, so its signature fact goes through that one.
			// The functions made from other declarations, which appear and go with them, in a module no edit touched.
			derivedStart = functions.length;
			for (constructor in ImplicitConstructors.add(classes)) {
				var qualified = constructor.owner + ".new";
				derivedClasses.set(constructor.owner, constructor.declaration);
				functions.push(AstFunctions.withName(constructor.method, qualified));
				derived.push(qualified);
				recordDerived(constructor.owner, constructor.method, qualified, owners.get(qualified));
				// A struct's memberwise constructor is made from its fields, and exists only while the structs it holds are not
				// native-layout.
				var base = constructor.base;
				facts.setDependencies(facts.id(FactAspect.Signature, qualified), base == null ? [
					for (owner in [constructor.owner].concat(constructor.held))
						facts.id(FactAspect.Members, owner)
				] : [facts.id(FactAspect.Signature, base + ".new")]);
			}
			// A class that implements an interface with variables has their hidden accessors (`InterfaceFieldAccessors`): typed, tracked
			// and invalidated as its own methods. An accessor's signature is the interface variable's, which the class's members name.
			for (accessor in InterfaceFieldAccessors.add(classes, interfaces)) {
				var qualified = accessor.owner + "." + accessor.method.name;
				var ownerMod = owners.get(accessor.owner + ".new");
				derivedClasses.set(accessor.owner, accessor.declaration);
				functions.push(AstFunctions.withName(accessor.method, qualified));
				if (ownerMod != null)
					owners.set(qualified, ownerMod);
				derived.push(qualified);
				recordDerived(accessor.owner, accessor.method, qualified, ownerMod);
				var dependencies = [facts.id(FactAspect.Members, accessor.owner)];
				for (iface in accessor.declaration.interfaces)
					switch iface {
						case NamedType(name) | AppliedType(name, _):
							dependencies.push(facts.id(FactAspect.Members, name));
						default:
					}
				facts.setDependencies(facts.id(FactAspect.Signature, qualified), dependencies);
			}
			// A class that implements an interface with default methods has a copy of each it neither declares nor inherits
			// (`InterfaceDefaults`): typed, tracked and invalidated as its own method. Its signature is the default's, in the class's
			// terms; its body reads the default's.
			for (copy in InterfaceDefaults.add(classes, interfaces)) {
				var qualified = copy.owner + "." + copy.method.name, source = copy.method.interfaceDefault;
				if (source != null)
					defaultCopies.set(qualified, source.owner + "." + copy.method.name);
				var ownerMod = owners.get(copy.owner + ".new");
				derivedClasses.set(copy.owner, copy.declaration);
				functions.push(AstFunctions.withName(copy.method, qualified));
				if (ownerMod != null)
					owners.set(qualified, ownerMod);
				derived.push(qualified);
				recordDerived(copy.owner, copy.method, qualified, ownerMod);
				var dependencies = [facts.id(FactAspect.Members, copy.owner)];
				if (source != null)
					dependencies.push(facts.id(FactAspect.TypeKind, source.owner));
				facts.setDependencies(facts.id(FactAspect.Signature, qualified), dependencies);
			}
			for (declaration in interfaces)
				for (method in declaration.methods)
					if (method.isDefault == true) {
						var ifaceMod = interfaceModules.get(declaration.name);
						if (ifaceMod != null)
							defaultUnits.set(declaration.name + "." + method.name, ifaceMod);
					}
			indexClassMetadata();
		}

		// Purity and no-return are whole-program facts over the canonical program, kept up to date with it: each answer a typed body
		// read (`FactAspect.Purity`, `FactAspect.NoReturn`) that moves moves its readers, which are typed again.
		// On a lazy body-only restart, restored purity and no-return answers are kept without parsing unchanged modules (ADR 0025, F5.3c).
		var purity = stayLazy ? context.state.purity : context.state.updatingPurity(),
			storedPurity = context.session == null ? null : context.session.storedPurity;
		if (!stayLazy) {
			purity.update(modules, names, derivedClasses, derived, owners, storedPurity);
			if (context.options.checkReuse)
				checkPurity(purity, storedPurity, classes, interfaces, enums, abstracts, typeAliases, programFunctions);
		}

		var invalid:Map<String, Bool> = [],
			recordInvalidations = context.session != null || context.options.checkReuse
				|| Sys.getEnv("HAXEON_EXPLAIN_INVALIDATION") != null,
			invalidationReasons:Null<Map<String, Array<InvalidationReason>>> = recordInvalidations ? [] : null,
			initialBuild = true;
		for (moduleName in names) {
			var state = modules.get(moduleName);
			if (state == null)
				continue;
			if (state.lastGoodRevision != 0)
				initialBuild = false;
		}
		if (initialBuild) {
			for (fn in functions)
				invalidate(invalid, invalidationReasons, fn.name, SourceRevision, owners.get(fn.name) ?? "");
			if (scope != null)
				scope.unitCheck = new UnitCheck(facts.changePoint(), [for (moduleName in names) moduleName => true],
					[]);
		} else if (facts.changedInBuild()) {
			// A unit is typed again when a fact it read, or one that fact goes through, changed after it was typed. When no fact
			// changed in this build, every unit is current. Only the build's modules' units are checked: another module's bodies are
			// not part of this program, and are checked when a build has it again. Every unit was current when the units of the
			// modules last checked were, so only those that read a fact changed since can have changed (`unitsReading`).
			var inBuild:Map<String, Bool> = [for (moduleName in names) moduleName => true];
			var candidates:Null<Array<Int>> = null, pending:Array<Int> = [];
			if (lastUnitCheck != null) {
				var sinceChecked = true;
				for (moduleName in names)
					if (!lastUnitCheck.modules.exists(moduleName))
						sinceChecked = false;
				// A unit found changed and not typed again since (an initializer whose field is gone) is changed still.
				if (sinceChecked)
					candidates = facts.unitsReading(lastUnitCheck.at);
				pending = lastUnitCheck.pending;
			}
			if (candidates != null && pending.length > 0) {
				var listed:Map<Int, Bool> = [for (id in candidates) id => true];
				for (id in pending)
					if (!listed.exists(id))
						candidates.push(id);
				candidates.sort((left, right) -> left - right);
			}
			var changedUnits:Array<Int> = [], changes:Array<Int> = [];
			if (context.options.checkReuse && candidates != null)
				checkUnitsReading(facts, candidates, inBuild);
			function check(id:Int):Void {
				var record = facts.unitRecord(id);
				if (record == null || !inBuild.exists(record.module))
					return;
				var state = modules.get(record.module);
				if (state == null)
					return;
				var unit = facts.name(id);
				var caller = record.specializations != null && state.revision == state.lastGoodRevision
					&& !state.packageCode && owners.exists(unit) && state.units.hasTyped(unit);
				changes.truncate(0);
				var changed = facts.firstChanged(record, caller ? changes : null);
				if (changed < 0)
					return;
				if (caller) {
					var requests = facts.rebuildRequests(record, changes, missing);
					if (requests != null) {
						for (request in requests)
							context.state.genericSpecializations.scheduleRebuild(request);
						facts.confirmUnit(id, record);
						return;
					}
				} else if (!unitExists(unit, owners, state) && !defaultUnits.exists(unit)) {
					facts.removeUnit(id);
					return;
				}
				changedUnits.push(id);
				var reason = readReason(unit, facts.aspect(changed), facts.name(changed));
				invalidate(invalid, invalidationReasons, unit, reason.kind, facts.name(changed), null, reason.via);
			}
			if (candidates != null) {
				for (id in candidates)
					check(id);
			} else {
				for (id in 0...facts.resultLimit)
					check(id);
			}
			if (scope != null)
				scope.unitCheck = new UnitCheck(facts.changePoint(), inBuild, changedUnits);
			// A function a change to another declaration made (an implicit constructor, an interface variable's accessor) and
			// never typed has nothing to be current with. Any other function is new only in a module that changed, which is typed
			// again as a whole (below). Package code's bodies are typed when the program reaches them (`DemandedBodies`), so one of
			// its functions never typed is one nothing reached yet, not a new one.
			for (name in derived) {
				var owner = owners.get(name), state = owner == null ? null : modules.get(owner);
				if (owner != null && state != null && !state.packageCode && !hasUnitRecord(facts, name, owner)
					&& !state.units.hasTyped(name) && !invalid.exists(name))
					invalidate(invalid, invalidationReasons, name, SourceRevision, owner, null, "new");
			}
		}
		// Rehydrated modules can retain field initializer fingerprints without
		// retaining the generated constructor body. Treat that missing body as
		// invalidated so normal typing and publication rebuild it.
		for (entry in implicitInitConstructors) {
			var state = modules.get(entry.owner);
			if (state == null || state.units.hasIr(entry.name))
				continue;
			invalidate(invalid, invalidationReasons, entry.name, SourceRevision, entry.owner);
		}
		// A call may resolve to a static extension without its body naming it (`text.trim()` after `using StringTools`). When the
		// extensions a module's code sees change, every body of the module is typed again.
		var changedExtensionModules:Null<Map<String, Bool>> = null;
		if (context.session != null || !initialBuild || recordInvalidations) {
			if (canReuseSnap && prevSnap != null && prevSnap.staticExtensions == staticExtensions) {
				for (idx in rebuiltIndices) {
					var moduleName = names[idx], moduleState = modules.get(moduleName);
					if (moduleState == null)
						continue;
					var key = staticExtensions.keyOfModule(moduleName),
						previousKey = moduleState.staticExtensionKey();
					if (previousKey == key)
						continue;
					if (previousKey != "")
						reachMayDrop = true;
					if (context.session != null)
						context.session.moduleRecord(context.state.writableState(moduleName, rollbackModules))
							.staticExtensionKey = key;
					if (!initialBuild || recordInvalidations) {
						if (changedExtensionModules == null)
							changedExtensionModules = [];
						changedExtensionModules.set(moduleName, true);
					}
				}
			} else {
				for (moduleName in names) {
					var moduleState = modules.get(moduleName);
					if (moduleState == null)
						continue;
					var key = staticExtensions.keyOfModule(moduleName),
						previousKey = moduleState.staticExtensionKey();
					if (previousKey == key)
						continue;
					if (previousKey != "")
						reachMayDrop = true;
					if (context.session != null)
						context.session.moduleRecord(context.state.writableState(moduleName, rollbackModules))
							.staticExtensionKey = key;
					if (!initialBuild || recordInvalidations) {
						if (changedExtensionModules == null)
							changedExtensionModules = [];
						changedExtensionModules.set(moduleName, true);
					}
				}
			}
		}
		if (changedExtensionModules != null)
			for (fn in functions) {
				var owner = owners.get(fn.name);
				if (owner != null && changedExtensionModules.exists(owner))
					invalidate(invalid, invalidationReasons, fn.name, StaticExtensions, owner);
			}
		var invalidated:Map<String, Bool> = invalid;
		var invalidModules:Map<String, Bool> = [];
		for (functionName in invalid.keys()) {
			var owner = owners.get(functionName);
			if (owner != null)
				invalidModules.set(owner, true);
		}
		for (moduleName in names) {
			var state = modules.get(moduleName);
			if (state != null && state.lastGoodRevision != state.revision)
				invalidModules.set(moduleName, true);
		}
		if (!initialBuild) {
			invalidated = [];
			for (name in invalid.keys())
				invalidated.set(name, true);
			// Semantic indexes are replaced as module-sized snapshots. If one function
			// changes meaning, or its source revision changes, refresh every function in
			// that module without reporting the unchanged functions as invalidated.
			if (!Maps.isEmpty(invalidModules))
				for (owner in invalidModules.keys()) {
					var state = modules.get(owner);
					if (state == null)
						continue;
					for (fn in state.canonicalAllFunctions)
						if (!invalid.exists(fn.name)) {
							// The refresh exists to rebuild a module's semantic index, which only editor services read. Without one, a
							// function that was typed and lowered from this revision of its module's source has nothing to redo: its
							// body, spans and dependencies are unchanged (anything that did change is invalid by another reason).
							if (!refreshUnchangedModules && typedAtCurrentRevision(state, fn.name))
								continue;
							invalidate(invalid, invalidationReasons, fn.name, ModuleSemanticSnapshot, owner);
						}
					var ownedDerived = derivedByModule.get(owner);
					if (ownedDerived != null)
						for (name in ownedDerived)
							if (!invalid.exists(name)) {
								if (!refreshUnchangedModules && typedAtCurrentRevision(state, name))
									continue;
								invalidate(invalid, invalidationReasons, name, ModuleSemanticSnapshot, owner);
							}
				}
		}
		session.lastBuild.moduleOrder = names.copy();
		session.lastBuild.entryModule = entryModule;
		session.lastBuild.aliasUniverseDigest = universeDigest;
		session.lastBuild.nativeAbiTarget = context.nativeLayoutTarget();
		var canonicalProgram:AstProgram = {
			packageName: null,
			imports: [],
			aliases: typeAliases,
			enums: enums,
			abstracts: abstracts,
			interfaces: interfaces,
			classes: classes,
			functions: programFunctions
		};
		// A library's body is typed when the program reaches it (docs/design/DEMAND_TYPING.md): one is selected when it is
		// reached and no build typed it since it last changed (`ModuleUnit.typedBody`), and left out when nothing reaches it.
		// One the program keeps is typed again when it changes, as every body was before; one a build typed and the prune
		// dropped is typed again when typed code reaches it (`ProgramTyper.typeReachedBodies`).
		function kept(name:String):Bool {
			var owner = owners.get(name);
			if (owner == null)
				return false;
			var state = modules.get(owner);
			if (state == null)
				return false;
			if (state.units.hasTyped(name))
				return true;
			// On a warm restart, a module skipped by `StoredModules.restore` (e.g. edited before restart,
			// `lastGoodRevision == 0`) or a unit restored `irPending` from a check-only build has `hasTyped == false`,
			// yet `DeclarationFacts` still records whether the previous build kept it.
			return !initialBuild && (state.lastGoodRevision == 0 || (lowers && state.units.irPending(name)))
				&& hasUnitRecord(facts, name, owner);
		}
		function typedBody(name:String):Bool {
			var owner = owners.get(name), state = owner == null ? null : modules.get(owner);
			if (state == null || !state.units.typedBody(name))
				return false;
			return !(lowers && state.units.irPending(name) && !state.units.hasTyped(name));
		}
		var retainScanned = context.session != null || context.options.checkReuse;
		var hasPendingIr = false;
		if (lowers)
			for (moduleName in names) {
				var state = modules.get(moduleName);
				if (state != null && state.units.anyPending()) {
					hasPendingIr = true;
					break;
				}
			}
		var settledWarm = canReuseSnap && prevSnap != null && !initialBuild && !hasPendingIr
			&& prevSnap.demandRoots == demandRoots;
		var changedKept = [for (name in invalid.keys()) if (kept(name)) name];
		if (lowers && hasPendingIr)
			for (moduleName in names) {
				var state = modules.get(moduleName);
				if (state != null && state.units.anyPending())
					for (fnName in state.units.pendingNames())
						if (!invalid.exists(fnName) && owners.get(fnName) == moduleName
							&& !state.units.hasTyped(fnName)
							&& hasUnitRecord(facts, fnName, moduleName))
							changedKept.push(fnName);
			}
		var walk = DemandedBodies.of(canonicalProgram, functions, functions.slice(derivedStart), owners, modules,
			programNames,
			entryPoint, context.exportedFunctions(), context.rootModules, lowers, changedKept, invalid,
			invalidModules,
			false, null, retainScanned, settledWarm, keptClasses, derivedByModule);
		var roots = [entryPoint].concat(context.exportedFunctions()).concat(context.rootModules).join("\n");
		if (roots != session.lastBuild.demandRoots) {
			reachMayDrop = reachMayDrop || session.lastBuild.demandRoots != "";
			session.lastBuild.demandRoots = roots;
		}
		// A changed body that names less than its last scan found can have been the last to reach a library body.
		if (!reachMayDrop)
			for (name => references in walk.scanned) {
				var owner = owners.get(name),
					state = owner == null ? null : modules.get(owner),
					before = state == null ? null : state.bodyReferencesOf(name);
				if (before != null && before.anyLeftOutOf(references)) {
					reachMayDrop = true;
					break;
				}
			}
		var wholeReach:Null<Map<String, Bool>> = null, checkedReach:Null<Map<String, Bool>> = null;
		if (!reachMayDrop && context.options.checkReuse)
			checkedReach = DemandedBodies.of(canonicalProgram, functions, functions.slice(derivedStart), owners,
				modules,
				programNames, entryPoint, context.exportedFunctions(), context.rootModules, lowers, changedKept,
				invalid,
				invalidModules, true,
				walk.scanned.copy()).reached;
		function rebuildEagerProgram():AstProgram {
			materializeAllEager();
			stayLazy = false;
			collectContributions();
			canonicalGeneratedByModule = [];
			for (module => lambdaNames in generatedByModule) {
				var list:Array<String> = [];
				for (lambdaName in lambdaNames.keys()) {
					owners.set(lambdaName, module);
					list.push(lambdaName);
				}
				canonicalGeneratedByModule.set(module, list);
			}
			derived = [];
			derivedClasses = [];
			derivedMethodsByClass = [];
			derivedByModule = [];
			derivedStart = functions.length;
			for (constructor in ImplicitConstructors.add(classes)) {
				var qualified = constructor.owner + ".new";
				derivedClasses.set(constructor.owner, constructor.declaration);
				functions.push(AstFunctions.withName(constructor.method, qualified));
				derived.push(qualified);
				recordDerived(constructor.owner, constructor.method, qualified, owners.get(qualified));
			}
			for (accessor in InterfaceFieldAccessors.add(classes, interfaces)) {
				var qualified = accessor.owner + "." + accessor.method.name;
				var ownerMod = owners.get(accessor.owner + ".new");
				derivedClasses.set(accessor.owner, accessor.declaration);
				functions.push(AstFunctions.withName(accessor.method, qualified));
				if (ownerMod != null)
					owners.set(qualified, ownerMod);
				derived.push(qualified);
				recordDerived(accessor.owner, accessor.method, qualified, ownerMod);
			}
			defaultCopies = [];
			for (copy in InterfaceDefaults.add(classes, interfaces)) {
				var qualified = copy.owner + "." + copy.method.name, source = copy.method.interfaceDefault;
				if (source != null)
					defaultCopies.set(qualified, source.owner + "." + copy.method.name);
				var ownerMod = owners.get(copy.owner + ".new");
				derivedClasses.set(copy.owner, copy.declaration);
				functions.push(AstFunctions.withName(copy.method, qualified));
				if (ownerMod != null)
					owners.set(qualified, ownerMod);
				derived.push(qualified);
				recordDerived(copy.owner, copy.method, qualified, ownerMod);
			}
			defaultUnits = [];
			for (declaration in interfaces)
				for (method in declaration.methods)
					if (method.isDefault == true) {
						var ifaceMod = interfaceModules.get(declaration.name);
						if (ifaceMod != null)
							defaultUnits.set(declaration.name + "." + method.name, ifaceMod);
					}
			indexClassMetadata();
			context.state.updatingPurity().update(modules, names, derivedClasses, derived, owners, storedPurity);
			canonicalProgram = {
				packageName: null,
				imports: [],
				aliases: typeAliases,
				enums: enums,
				abstracts: abstracts,
				interfaces: interfaces,
				classes: classes,
				functions: programFunctions
			};
			return canonicalProgram;
		}
		if (reachMayDrop) {
			if (stayLazy) {
				// The edited body dropped a reference, so whole-program reachability + sweep needs all modules.
				rebuildEagerProgram();
			}
			walk = DemandedBodies.of(canonicalProgram, functions, functions.slice(derivedStart), owners, modules,
				programNames,
				entryPoint, context.exportedFunctions(), context.rootModules, lowers, changedKept, invalid,
				invalidModules,
				true,
				walk.scanned);
			wholeReach = walk.reached;
		}
		// The next walk follows what this one scanned; a compile that keeps no session has no next walk.
		var scope = context.session;
		if (scope != null)
			for (name => references in walk.scanned) {
				var owner = owners.get(name);
				if (owner != null && modules.exists(owner)) {
					var writable = context.state.writableState(owner, rollbackModules);
					scope.moduleRecord(writable).bodyReferences.set(name, references);
				}
			}
		var demanded = walk.reached,
			selected:Map<String, Bool> = [];
		var declared:Null<Map<String, Bool>> = null;
		for (name in invalid.keys())
			if (demanded.exists(name) || kept(name))
				selected.set(name, true);
			else {
				if (declared == null)
					declared = [for (fn in functions) fn.name => true];
				if (!declared.exists(name))
					selected.set(name, true);
			}
		for (name in demanded.keys())
			if (!selected.exists(name) && !typedBody(name))
				selected.set(name, true);
		// A default is checked in its interface's terms when it is new, when what it read changed (above), or when its module's
		// snapshot is refreshed; a library's when a copy of it is reached, as its bodies are typed when the program reaches them.
		var reachedDefaults:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var copied = defaultCopies.get(name);
			if (copied != null)
				reachedDefaults.set(copied, true);
		}
		for (unit => module in defaultUnits) {
			var state = modules.get(module);
			if (state == null || selected.exists(unit) || state.packageCode && !reachedDefaults.exists(unit))
				continue;
			if (initialBuild || !hasUnitRecord(facts, unit, module)
				|| refreshUnchangedModules && invalidModules.exists(module))
				selected.set(unit, true);
		}
		var materializeNameFn:Null<(SemanticProgram, String) -> Void> = null;
		var materializeAllFn:Null<SemanticProgram->Void> = null;
		if (stayLazy) {
			function resolveLazyModule(target:String):Null<String> {
				var mod = owners.get(target);
				if (mod != null && lazySet.exists(mod))
					return mod;
				mod = programNames.declarationModule(target);
				if (mod != null && lazySet.exists(mod))
					return mod;
				var other = programNames.otherNameTargets.get(target);
				if (other != null) {
					mod = programNames.declarationModule(other);
					if (mod != null && lazySet.exists(mod))
						return mod;
				}
				if (lazySet.exists(target))
					return target;
				var dot = target.lastIndexOf(".");
				while (dot > 0) {
					var parent = target.substr(0, dot);
					mod = programNames.declarationModule(parent);
					if (mod != null && lazySet.exists(mod))
						return mod;
					other = programNames.otherNameTargets.get(parent);
					if (other != null) {
						mod = programNames.declarationModule(other);
						if (mod != null && lazySet.exists(mod))
							return mod;
					}
					if (lazySet.exists(parent))
						return parent;
					dot = parent.lastIndexOf(".");
				}
				return null;
			}
			function materializeLazyModule(semantic:SemanticProgram, moduleName:String):Void {
				if (!lazySet.exists(moduleName))
					return;
				lazySet.remove(moduleName);
				var state = modules.get(moduleName);
				if (state == null)
					return;
				var parseFn = ensureParsed;
				if (state.ast == null && parseFn != null) {
					parseFn([state]);
					state = modules.get(moduleName);
				}
				if (state == null)
					return;
				var built = canonicalizeModule(makeCanonicalJob(moduleName, state), programNames,
					requireNameIndex());
				commitCanonicalModule(moduleName, state, built);
				for (iface in built.interfaces)
					interfaceModules.set(iface.name, moduleName);
				for (fn in built.functions)
					owners.set(fn.name, moduleName);
				for (cls in built.classes)
					owners.set(cls.name + ".new", moduleName);
				var builtGenerated = built.generated;
				if (builtGenerated != null) {
					generatedByModule.set(moduleName, builtGenerated);
					for (lambdaName in builtGenerated.keys())
						owners.set(lambdaName, moduleName);
				}
				// Materialize bases/interfaces of any class in this module that needs derived methods.
				var modClasses = built.classes.copy();
				var needsDerived = false;
				var extraClasses:Array<AstClass> = [],
					extraInterfaces:Array<compiler.syntax.Ast.AstInterface> = [];
				var seenExtraClasses:Map<String, Bool> = [for (c in modClasses) c.name => true];
				var seenExtraInterfaces:Map<String, Bool> = [for (i in built.interfaces) i.name => true];
				function ensureBaseChain(type:Null<AstType>):Void
					switch type {
						case NamedType(baseName) | AppliedType(baseName, _):
							if (seenExtraClasses.exists(baseName))
								return;
							var baseMod = resolveLazyModule(baseName);
							if (baseMod != null)
								materializeLazyModule(semantic, baseMod);
							var baseDecl = semantic.declarations.classes.entry(baseName);
							if (baseDecl != null) {
								seenExtraClasses.set(baseName, true);
								extraClasses.push(baseDecl);
								ensureBaseChain(baseDecl.base);
							}
						default:
					}
				function ensureIfaceChain(type:Null<AstType>):Void
					switch type {
						case NamedType(ifaceName) | AppliedType(ifaceName, _):
							if (seenExtraInterfaces.exists(ifaceName))
								return;
							var ifaceMod = resolveLazyModule(ifaceName);
							if (ifaceMod != null)
								materializeLazyModule(semantic, ifaceMod);
							var ifaceDecl = semantic.declarations.interfaces.entry(ifaceName);
							if (ifaceDecl != null) {
								seenExtraInterfaces.set(ifaceName, true);
								extraInterfaces.push(ifaceDecl);
								for (b in ifaceDecl.bases)
									ensureIfaceChain(b);
							}
						default:
					}
				for (cls in modClasses) {
					var hasNew = false;
					for (m in cls.methods)
						if (m.name == "new") {
							hasNew = true;
							break;
						}
					if (!hasNew && (cls.base != null || cls.isStruct == true)) {
						needsDerived = true;
						ensureBaseChain(cls.base);
					}
					if (cls.interfaces.length > 0) {
						needsDerived = true;
						for (iface in cls.interfaces)
							ensureIfaceChain(iface);
					}
				}
				if (needsDerived) {
					var combinedClasses = modClasses.concat(extraClasses);
					var combinedInterfaces = built.interfaces.concat(extraInterfaces);
					var ownNames:Map<String, Bool> = [for (c in modClasses) c.name => true];
					for (constructor in ImplicitConstructors.add(combinedClasses))
						if (ownNames.exists(constructor.owner)) {
							var qualified = constructor.owner + ".new";
							owners.set(qualified, moduleName);
							derived.push(qualified);
						}
					for (accessor in InterfaceFieldAccessors.add(combinedClasses, combinedInterfaces))
						if (ownNames.exists(accessor.owner)) {
							var qualified = accessor.owner + "." + accessor.method.name;
							owners.set(qualified, moduleName);
							derived.push(qualified);
						}
					for (copy in InterfaceDefaults.add(combinedClasses, combinedInterfaces))
						if (ownNames.exists(copy.owner)) {
							var qualified = copy.owner + "." + copy.method.name,
								source = copy.method.interfaceDefault;
							if (source != null)
								defaultCopies.set(qualified, source.owner + "." + copy.method.name);
							owners.set(qualified, moduleName);
							derived.push(qualified);
						}
					modClasses = combinedClasses.slice(0, modClasses.length);
				}
				semantic.registerModule({
					packageName: null,
					imports: [],
					aliases: built.aliases,
					enums: built.enums,
					abstracts: built.abstracts,
					interfaces: built.interfaces,
					classes: modClasses,
					functions: built.programFunctions
				});
			}
			materializeNameFn = (semantic:SemanticProgram, target:String) -> {
				var mod = resolveLazyModule(target);
				if (mod != null)
					materializeLazyModule(semantic, mod);
			};
			materializeAllFn = (semantic:SemanticProgram) -> {
				var remaining = [for (mod in lazySet.keys()) mod];
				if (remaining.length == 0)
					return;
				var parseFn = ensureParsed;
				if (parseFn != null) {
					var batch:Array<ModuleState> = [];
					for (mod in remaining) {
						var s = modules.get(mod);
						if (s != null && s.ast == null)
							batch.push(s);
					}
					if (batch.length > 0)
						parseFn(batch);
				}
				for (mod in remaining)
					materializeLazyModule(semantic, mod);
			};
		}
		if (context.session != null) {
			if (!stayLazy) {
				context.session.assemblySnapshot = {
					builtAt: facts.revision,
					entryModule: entryModule,
					aliasRevision: aliasRevision,
					moduleOrder: session.lastBuild.moduleOrder,
					demandRoots: roots,
					staticExtensions: staticExtensions,
					moduleSlices: moduleSlices,
					functions: functions,
					programFunctions: programFunctions,
					typeAliases: typeAliases,
					enums: enums,
					abstracts: abstracts,
					interfaces: interfaces,
					classes: classes,
					owners: canReuseSnap && prevSnap != null ? prevSnap.owners : owners.copy(),
					interfaceModules: interfaceModules,
					canonicalGeneratedByModule: canonicalGeneratedByModule,
					derived: derived,
					derivedClasses: derivedClasses,
					derivedMethodsByClass: derivedMethodsByClass,
					derivedByModule: derivedByModule,
					derivedStart: derivedStart,
					defaultCopies: defaultCopies,
					defaultUnits: defaultUnits,
					keptClasses: keptClasses,
					implicitInitConstructors: implicitInitConstructors
				};
			} else
				context.session.assemblySnapshot = null;
		}
		var invalidatedAt = Sys.time() * 1000.0;
		var result:Null<SemanticAssemblyResult> = null;
		var materializeProgramFn:Null<() -> AstProgram> = !stayLazy ? null : () -> {
			var fullProgram = rebuildEagerProgram();
			var assembled = result;
			if (assembled != null) {
				assembled.canonicalProgram = fullProgram;
				assembled.functions = functions;
				while (assembled.derived.length > 0)
					assembled.derived.pop();
				for (d in derived)
					assembled.derived.push(d);
				assembled.owners.clear();
				for (k => v in owners)
					assembled.owners.set(k, v);
				assembled.generatedByModule.clear();
				for (k => v in generatedByModule)
					assembled.generatedByModule.set(k, v);
				assembled.defaultCopies.clear();
				for (k => v in defaultCopies)
					assembled.defaultCopies.set(k, v);
				assembled.defaultUnits.clear();
				for (k => v in defaultUnits)
					assembled.defaultUnits.set(k, v);
				assembled.interfaceModules.clear();
				for (k => v in interfaceModules)
					assembled.interfaceModules.set(k, v);
			}
			return fullProgram;
		};
		result = {
			syntaxResolutions: syntaxResolutions,
			canonicalProgram: canonicalProgram,
			functions: functions,
			derived: derived,
			owners: owners,
			staticExtensions: staticExtensions,
			generatedByModule: generatedByModule,
			defaultCopies: defaultCopies,
			defaultUnits: defaultUnits,
			interfaceModules: interfaceModules,
			staleModules: invalidModules,
			invalidated: invalidated,
			restoredDeclarationsValid: canReuseRestoredDeclarations && facts.declarationsChangedAt < facts.buildRevision
				&& !reachMayDrop,
			lazyRestart: stayLazy,
			materializeName: materializeNameFn,
			materializeAll: materializeAllFn,
			materializeProgram: materializeProgramFn,
			selected: selected,
			wholeReach: wholeReach,
			checkedReach: checkedReach,
			invalidations: invalidationReasons == null ? [] : orderedInvalidations(invalidationReasons),
			entryPoint: entryPoint,
			entrySpan: context.state.executableEntrySpan(entryModule),
			inferredDeclarations: programNames.inferredDeclarations,
			facts: {
				pure: purity.pure,
				noReturn: purity.noReturn,
				inference: purity.currentTables
			},
			aliasSetupMs: aliasesPreparedAt - startedAt,
			canonicalizationMs: canonicalizedAt - aliasesPreparedAt,
			contributionReuseMs: contributionReuseMs,
			contributionRebuildMs: contributionRebuildMs,
			invalidationMs: invalidatedAt - canonicalizedAt,
			allocatedBytes: Collector.allocatedBytes() - allocatedAtStart
		};
		return result;
	}

	static function aliasUniverseDigest(universe:String):String {
		var digest = new compiler.query.WideDigest();
		digest.string(universe);
		digest.finish();
		return digest.first + ":" + digest.second + ":" + digest.third + ":" + digest.fourth;
	}

	/** Canonicalizes one module into worker-local arrays; reads only immutable `programNames` and `nameIndex` tables. */
	static function canonicalizeModule(job:CanonicalModuleJob, programNames:ProgramNames,
			nameIndex:ProgramNameIndex,
			?sharedBuilder:compiler.syntax.AstBody.AstBodyBuilder):CanonicalModuleResult {
		var name = job.name,
			ast = job.ast,
			importedTypes = job.importedTypes,
			sourceTypeAliases = programNames.sourceTypeAliases,
			aliasesByModule = programNames.aliasesByModule,
			enumCasesByType = programNames.enumCasesByType;
		var scope = scopeKey(ast),
			locals = LocalScope.ofNames([]),
			aliases = AliasTable.of(importedTypes);
		aliases.useModuleFieldStorage(programNames.moduleFieldStorage, programNames.moduleTypeStatics,
			programNames.moduleMembers);
		aliases.usePatternConstants(programNames.patternConstants);
		var namespaceUses:Array<AliasTable.ModuleNamespaceUse> = [];
		aliases.recordNamespaceUses(namespaceUses);
		// An explicit import outranks a same-named type elsewhere in the
		// program, such as an unpackaged `Path` shadowing `import nav.Path`.
		// Unpackaged names wait until the current package's own types are in:
		// in `package nav`, a plain `Path` is `nav.Path`, as in Haxe.
		aliases.attachDotted(nameIndex.dottedSourceAliases);
		var constructorTargets:Map<String, String> = [],
			ambiguousConstructors:Map<String, Bool> = [];
		for (imported in ast.imports) {
			var importPath = imported.path;
			var importedList:Array<String> = [],
				importConstructors:Map<String, String> = [],
				ambiguousImportConstructors:Map<String, Bool> = [];
			if (ModuleAnalyzer.isWildcardImport(importPath)) {
				// `import pack.Type.*` imports the type's statics: an enum's constructors and an enum abstract's values are among
				// them, as in Haxe. A package's wildcard imports its types without their constructors.
				var wildcardType = sourceTypeAliases.get(ModuleAnalyzer.importModulePath(importPath));
				if (wildcardType != null)
					importedList.push(wildcardType);
			} else {
				var importedType = sourceTypeAliases.get(importPath);
				if (importedType != null)
					importedList.push(importedType);
				// Importing a module imports every type declared in it, and with
				// each enum its constructors, as in Haxe.
				var moduleAliases = aliasesByModule.get(importPath);
				if (moduleAliases != null
					&& (imported.alias == null || imported.alias == QualifiedName.last(importPath)))
					for (entry in moduleAliases)
						if (importedList.indexOf(entry.declarationName) < 0)
							importedList.push(entry.declarationName);
			}
			for (type in importedList) {
				var cases = enumCasesByType.get(type);
				if (cases != null)
					for (caseName in cases)
						if (!importConstructors.exists(caseName))
							importConstructors.set(caseName, type + "." + caseName);
						// The same enum reached through its module and through
						// its own import is not a clash.
						else if (importConstructors.get(caseName) != type + "." + caseName)
							ambiguousImportConstructors.set(caseName, true);
			}
			// A later explicit import supplies the default constructor, as in Haxe.
			// Collisions within a single module import remain ambiguous.
			for (caseName => target in importConstructors) {
				constructorTargets.set(caseName, target);
				if (ambiguousImportConstructors.exists(caseName))
					ambiguousConstructors.set(caseName, true);
				else
					ambiguousConstructors.remove(caseName);
			}
		}
		for (imported in ast.imports) {
			var importPath = imported.path;
			var importedModule = ModuleAnalyzer.importModulePath(importPath);
			var moduleAliases = aliasesByModule.get(importedModule);
			if (moduleAliases != null
				&& (imported.alias == null || imported.alias == QualifiedName.last(importPath)))
				for (entry in moduleAliases) {
					var qualifiedSourceName = entry.sourceName;
					if (StringTools.startsWith(qualifiedSourceName, importedModule + ".")) {
						var nestedStart = importedModule.length + 1,
							nestedName = qualifiedSourceName.substring(nestedStart, qualifiedSourceName.length);
						if (nestedName.indexOf(".") < 0 && !aliases.exists(nestedName))
							aliases.set(nestedName, entry.declarationName);
					}
				}
		}
		var packageTypes = job.packageTypes;
		if (packageTypes != null) {
			var shadowed = ImportShadowing.ambiguousNames(ast, importedTypes, packageTypes);
			if (!Maps.isEmpty(shadowed))
				for (shadowName => marker in shadowed)
					aliases.set(shadowName, marker);
			for (layer in packageTypes)
				aliases.attach(layer);
		}
		aliases.attachPlain(nameIndex.plainSourceAliases);
		aliases.attachPlain(nameIndex.preludeAliases);
		ModuleCanonicalizer.addDeclaredTypeAliases(aliases, ast, name);
		// A type a root-package module declares beside its own is seen only where it is declared or imported.
		for (subtype in nameIndex.rootModuleSubtypes)
			if (!aliases.exists(subtype))
				aliases.set(subtype, NameMarker.unimported(subtype));
		// Enum constructors imported through their enum type are expression aliases, so a type of the same name keeps it in
		// type positions such as `new Tabs()`. In an expression an imported constructor comes before a type of the package or
		// the program, as in Haxe (`Lambda(3)` with `import pack.Shape` is Shape's constructor, not the class `Lambda`); a
		// type the module declares or imports by name keeps the name; a root module's type it neither declares nor imports
		// (a marker) does not.
		for (caseName => target in constructorTargets)
			if (!ambiguousConstructors.exists(caseName) && !importedTypes.exists(caseName)
				&& (!aliases.setsOwn(caseName) || NameMarker.isMarker(aliases.get(caseName))))
				ModuleCanonicalizer.addExpressionAlias(aliases, caseName, target);
		var localAliases:Array<compiler.syntax.Ast.AstTypeAlias> = [],
			localEnums:Array<compiler.syntax.Ast.AstEnum> = [],
			localAbstracts:Array<compiler.syntax.Ast.AstAbstract> = [],
			localInterfaces:Array<compiler.syntax.Ast.AstInterface> = [],
			localClasses:Array<AstClass> = [],
			localFunctions:Array<AstFunction> = [],
			localProgramFunctions:Array<AstFunction> = [],
			constructors:Array<String> = [],
			localGenerated:Map<String, Map<String, Bool>> = [];
		// The module's functions and variables are named before any of its declarations is, so an abstract's or enum's
		// methods reach them as a class's do. Module-level variables (static fields of the module's class, see
		// ModuleFields) are named as the functions are.
		for (fn in ast.functions)
			locals.set(fn.name, true);
		if (ast.fields != null)
			for (field in ast.fields)
				locals.set(field.name, true);
		var ownedBuilder = sharedBuilder == null;
		var bodyBuilder = sharedBuilder != null ? sharedBuilder : new compiler.syntax.AstBody.AstBodyBuilder();
		// A module-level one `@:only` left out of this target is still the module's name, so a use reaches the error naming
		// its targets.
		for (declaration in job.leftOut) {
			var member = declaration.member;
			if (declaration.moduleLevel && member != null)
				locals.set(member, true);
		}
		for (interfaceDecl in ast.interfaces)
			localInterfaces.push(ModuleCanonicalizer.canonicalInterface(interfaceDecl, aliases, ast.packageName, name,
				locals, bodyBuilder));
		for (alias in ast.aliases)
			localAliases.push(ModuleCanonicalizer.canonicalAlias(alias, aliases, ast.packageName, name));
		for (enumDecl in ast.enums) {
			var canonicalEnum = ModuleCanonicalizer.canonicalEnum(enumDecl, aliases, ast.packageName, name,
				locals);
			localEnums.push(canonicalEnum);
			// Its methods are typed, tracked and invalidated as an abstract's are: each is typed once, which checks it
			// (`ProgramTyper.checkEnumMethods`), and its code is made from that per enum instance a call asks for.
			if (canonicalEnum.methods != null)
				for (method in canonicalEnum.methods) {
					var qualified = canonicalEnum.name + "." + method.name;
					localFunctions.push(AstFunctions.withName(method, qualified));
					LambdaCollector.collectBody(method.body, qualified, name, localGenerated);
				}
		}
		for (abstractDecl in ast.abstracts) {
			var canonicalAbstract = ModuleCanonicalizer.canonicalAbstract(abstractDecl, aliases, ast.packageName,
				name, locals, bodyBuilder);
			localAbstracts.push(canonicalAbstract);
			for (method in canonicalAbstract.methods) {
				var qualified = canonicalAbstract.name + "." + method.name;
				localFunctions.push(AstFunctions.withName(method, qualified));
				LambdaCollector.collectBody(method.body, qualified, name, localGenerated);
			}
		}
		for (fn in ast.functions) {
			var canonical = ModuleCanonicalizer.canonicalFunction(fn, name, locals, null, aliases,
				bodyBuilder);
			localFunctions.push(canonical);
			localProgramFunctions.push(canonical);
			LambdaCollector.collectBody(canonical.body, canonical.name, name, localGenerated);
		}
		for (classDecl in ast.classes) {
			var className = ModuleCanonicalizer.typePath(name, ast.packageName, classDecl.name,
				classDecl.visibility),
				classAliases = aliases.child();
			for (field in classDecl.fields)
				if (constructorTargets.exists(field.name)
					&& classAliases.get(field.name) == constructorTargets.get(field.name))
					classAliases.remove(field.name);
			for (parameter in classDecl.typeParameters)
				classAliases.set(parameter, parameter);
			var parsedBase = classDecl.base,
				canonicalBase:Null<compiler.syntax.Ast.AstType> = null;
			if (parsedBase != null)
				canonicalBase = ModuleCanonicalizer.canonicalType(parsedBase, classAliases,
					classDecl.typeParameters);
			var classMethods:Array<AstFunction> = [];
			for (method in classDecl.methods) {
				var canonical = ModuleCanonicalizer.canonicalFunction(method, name, locals,
					className + "." + method.name, classAliases, bodyBuilder);
				localFunctions.push(canonical);
				classMethods.push(AstFunctions.withName(canonical, method.name));
				LambdaCollector.collectBody(canonical.body, canonical.name, name, localGenerated);
			}
			var canonicalFields:Array<compiler.syntax.Ast.AstField> = [];
			for (field in classDecl.fields) {
				var initializer = ModuleCanonicalizer.canonicalOptionalExpression(field.initializer, name,
					locals, classAliases);
				if (initializer != null)
					LambdaCollector.collectExpression(initializer, InitializerUnit.of(className, field.name), name,
						localGenerated);
				canonicalFields.push({
					name: field.name,
					nameSpan: field.nameSpan,
					visibility: field.visibility,
					metadata: ModuleCanonicalizer.canonicalMetadata(field.metadata, name, locals,
						classAliases),
					// An unannotated field's type is its initializer's, typed on demand (`DeclarationTypeTable`).
					type: field.type == null ? null : ModuleCanonicalizer.canonicalType(field.type, classAliases,
						classDecl.typeParameters),
					initializer: initializer,
					readAccess: field.readAccess,
					writeAccess: field.writeAccess,
					isStatic: field.isStatic,
					isInline: field.isInline,
					isFinal: field.isFinal,
					span: field.span,
					declarationSpan: field.declarationSpan
				});
			}
			localClasses.push({
				name: className,
				nameSpan: null,
				isStruct: classDecl.isStruct,
				isExtern: classDecl.isExtern,
				isAbstract: classDecl.isAbstract,
				isFinal: classDecl.isFinal,
				typeParameters: classDecl.typeParameters,
				typeConstraints: ModuleCanonicalizer.canonicalConstraints(classDecl.typeConstraints, classAliases,
					classDecl.typeParameters),
				visibility: classDecl.visibility,
				metadata: ModuleCanonicalizer.canonicalMetadata(classDecl.metadata, name, locals,
					classAliases),
				base: canonicalBase,
				interfaces: [
					for (interfaceType in classDecl.interfaces)
						ModuleCanonicalizer.canonicalType(interfaceType, classAliases, classDecl.typeParameters)
				],
				fields: canonicalFields,
				methods: classMethods,
				span: classDecl.span
			});
			// A class has a constructor function when it declares one or initializes an instance field.
			var constructed = false;
			for (method in classDecl.methods)
				if (method.name == "new")
					constructed = true;
			for (field in classDecl.fields)
				if (!field.isStatic && field.initializer != null)
					constructed = true;
			if (constructed)
				constructors.push(className + ".new");
		}
		if (ownedBuilder)
			bodyBuilder.release();
		return {
			scope: scope,
			aliases: localAliases,
			enums: localEnums,
			abstracts: localAbstracts,
			interfaces: localInterfaces,
			classes: localClasses,
			functions: localFunctions,
			programFunctions: localProgramFunctions,
			namespaceUses: namespaceUses,
			constructors: constructors,
			generated: localGenerated.get(name)
		};
	}

	/**
	 * The names every module of the build sees (`ProgramNames`): each module's part (`ModuleNames`) is made again only for a module
	 * parsed again, and the whole only when a module's part changed; both are put in the session's database, which keeps them
	 * across builds. With `--check-reuse` the names are made afresh from every module and compared.
	 */
	static function programNames(context:CompilationContext, names:Array<String>):ProgramNames {
		var state = context.state,
			database = state.queries,
			perModule = state.moduleNames,
			order:Array<String> = [],
			contributions:Array<ModuleNames> = [];
		var pendingIndices:Array<Int> = [],
			pendingNames:Array<String> = [],
			pendingStates:Array<ModuleState> = [],
			ids:Array<Int> = [],
			resolved:Array<Null<ModuleNames>> = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null)
				continue;
			var id = state.inputs.moduleId(name), kept = perModule.kept(id);
			var slot = order.length;
			order.push(name);
			ids.push(id);
			if (module.ast == null && module.outline != null) {
				var outline = module.outline;
				if (kept != null && kept.madeFromOutline(outline)) {
					resolved.push(kept);
				} else {
					resolved.push(null);
					pendingIndices.push(slot);
					pendingNames.push(name);
					pendingStates.push(module);
				}
			} else {
				var ast = module.parsedAst();
				if (kept != null && kept.madeFrom(ast)) {
					resolved.push(kept);
				} else {
					resolved.push(null);
					pendingIndices.push(slot);
					pendingNames.push(name);
					pendingStates.push(module);
				}
			}
		}
		if (pendingIndices.length > 0) {
			var built:Array<Null<ModuleNames>> = [];
			built.resize(pendingIndices.length);
			var threads = pendingIndices.length >= 16 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1)
				compiler.core.Parallel.forEachWith(pendingIndices.length, threads, () -> 0, (index, _) -> {
					var mod = pendingStates[index], modName = pendingNames[index];
					built[index] = mod.ast == null && mod.outline != null
						? ModuleNames.fromOutline(modName, mod.outline)
						: new ModuleNames(modName, mod.parsedAst());
				}, 8);
			else
				for (index in 0...pendingIndices.length) {
					var mod = pendingStates[index], modName = pendingNames[index];
					built[index] = mod.ast == null && mod.outline != null
						? ModuleNames.fromOutline(modName, mod.outline)
						: new ModuleNames(modName, mod.parsedAst());
				}
			for (index in 0...pendingIndices.length)
				resolved[pendingIndices[index]] = built[index];
		}
		for (slot in 0...order.length) {
			var entry = resolved[slot];
			if (entry == null)
				throw new InternalError('Missing resolved ModuleNames for "${order[slot]}"');
			contributions.push(perModule.put(database, ids[slot], entry));
		}
		var whole = state.programNames, kept = whole.kept(0);
		if (kept == null || !kept.madeFrom(order, contributions))
			return whole.put(database, 0, new ProgramNames(order, contributions, state.modules));
		if (context.options.checkReuse) {
			var fresh = new ProgramNames(order, [for (name in order) {
				var module = state.modules.get(name);
				if (module == null)
					throw new InternalError('Missing module "$name" while checking program names');
				module.ast == null && module.outline != null
					? ModuleNames.fromOutline(name, module.outline)
					: new ModuleNames(name, module.parsedAst());
			}], state.modules);
			var difference = kept.difference(fresh);
			if (difference != null)
				throw new InternalError('--check-reuse: the kept names every module sees differ in $difference');
		}
		// Made from other parses that give the same names: the same tables, without the parses.
		var made = kept.madeFromThese(contributions) ? kept : new ProgramNames(order, contributions, state.modules,
			kept);
		return whole.put(database, 0, made);
	}

	/**
	 * `--check-reuse`: the purity and never-returns answers kept across builds are what inference anew finds over the canonical
	 * program, over the typer's own signature table: purity inferred over any other scope can disagree with what typing relied on.
	 */
	static function checkPurity(purity:ProgramPurity, stored:Null<compiler.semantic.StoredPurity>,
			classes:Array<AstClass>,
			interfaces:Array<compiler.syntax.Ast.AstInterface>, enums:Array<compiler.syntax.Ast.AstEnum>,
			abstracts:Array<compiler.syntax.Ast.AstAbstract>, aliases:Array<compiler.syntax.Ast.AstTypeAlias>,
			programFunctions:Array<AstFunction>):Void {
		var signatures:Map<String, AstFunction> = [];
		SemanticProgram.fillSignatures(interfaces, classes, abstracts, programFunctions, signatures, null);
		purity.check(signatures, [for (decl in classes) decl.name => decl],
			[for (decl in interfaces) decl.name => decl],
			[for (decl in enums) decl.name => decl], [for (decl in abstracts) decl.name => decl],
			[for (decl in aliases) decl.name => decl], stored);
	}

	/** `--check-reuse`: every unit of the build that read a fact changed after it was typed is among `candidates`, or pending. */
	static function checkUnitsReading(facts:DeclarationFacts, candidates:Array<Int>, inBuild:Map<String, Bool>):Void {
		var found:Map<Int, Bool> = [for (id in candidates) id => true];
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record == null || !inBuild.exists(record.module) || found.exists(id))
				continue;
			var changed = facts.firstChanged(record);
			if (changed >= 0)
				throw new compiler.core
					.InternalError('--check-reuse: unit ${facts.name(id)} read ${facts.name(changed)} '
					+ '(${facts.aspect(changed)}, changed at ${facts.changedRevision(changed)}, typed at ${record.revision}), '
					+ "which changed but which the changes since the last check do not lead to");
		}
	}

	/**
	 * Moves the facts of the program's module set since `previous` (the last build's names), and returns the modules that entered
	 * it, each true when its declarations are new to the facts; null when the program has the modules it had.
	 *
	 * A module whose file is removed (`SessionState.removedModules`) leaves the facts as removed declarations do (`DeclarationPrints`).
	 * One the entry no longer reaches stays in the session, and so do its prints: only the kinds it declares move, since the program's
	 * sets of every declaration of a kind lose it (`DeclarationPrints.moveMembership`), and its prints are kept for when it is reached
	 * again (`ModulePrintTables.park`). Coming back, it moves those kinds again and any fact of its prints another module moved
	 * meanwhile, and its declarations are compared with its prints as an unchanged module's are. So a session switching between
	 * entries types nothing again for the switch alone: the facts of a module are its declarations', not the program's.
	 */
	static function moduleSetFacts(session:compiler.compilation.SessionState, facts:DeclarationFacts,
			previous:Null<ProgramNames>, current:ProgramNames):Null<Map<String, Bool>> {
		var removed = session.removedModules;
		if (removed.iterator().hasNext())
			session.removedModules = [];
		var none:DeclarationPrints.CanonicalContribution = {
			aliases: [],
			enums: [],
			abstracts: [],
			interfaces: [],
			classes: [],
			functions: []
		};
		function leaveFacts(name:String):Void {
			var prints = facts.prints.of(name);
			if (prints != null) {
				DeclarationPrints.update(facts, prints, none, false, null);
				facts.prints.remove(name);
			}
		}
		// A removed module kept out of the program leaves no build's module order, so its prints are dropped here.
		for (name in removed.keys())
			if (!session.modules.exists(name))
				leaveFacts(name);
		var previousOrder = previous != null ? previous.moduleOrder
			: (session.lastBuild.moduleOrder.length > 0 ? session.lastBuild.moduleOrder : null);
		if (previousOrder == null)
			return null;
		if (previous != null && previous.sameModules(current))
			return null;
		if (previous == null
			&& compiler.compilation.SessionState.sameDependencies(previousOrder, current.moduleOrder))
			return null;
		var now:Map<String, Bool> = [for (name in current.moduleOrder) name => true],
			before:Map<String, Bool> = [];
		for (name in previousOrder) {
			before.set(name, true);
			if (now.exists(name))
				continue;
			var prints = facts.prints.of(name);
			if (!session.modules.exists(name))
				leaveFacts(name);
			else if (prints != null) {
				DeclarationPrints.moveMembership(facts, prints, -1);
				facts.prints.park(name, facts.buildRevision);
			}
		}
		var arrived:Map<String, Bool> = [];
		for (name in current.moduleOrder) {
			if (before.exists(name))
				continue;
			var leftAt = facts.prints.returned(name), prints = facts.prints.of(name);
			if (leftAt != null && prints != null)
				DeclarationPrints.moveMembership(facts, prints, leftAt);
			arrived.set(name, leftAt == null || prints == null);
		}
		return Maps.isEmpty(arrived) ? null : arrived;
	}

	/** A module's canonical declarations as its state holds them, which `DeclarationPrints` prints. */
	static function canonicalContribution(state:ModuleState):DeclarationPrints.CanonicalContribution
		return {
			aliases: state.canonicalAliases,
			enums: state.canonicalEnums,
			abstracts: state.canonicalAbstracts,
			interfaces: state.canonicalInterfaces,
			classes: state.canonicalClasses,
			functions: state.canonicalAllFunctions
		};

	/**
	 * What a module's canonical declarations are resolved in besides their own text and the names every module sees (the alias
	 * key, compared apart): the module's package, imports, `using`s and the names it declares. Two canonicalizations in the same
	 * scope, with the same alias key, make the same canonical form of the same text.
	 */
	static function scopeKey(ast:AstProgram):String {
		var parts = [ast.packageName == null ? "" : ast.packageName];
		for (imported in ast.imports)
			parts.push("import " + imported.path + (imported.alias == null ? "" : " as " + imported.alias));
		if (ast.usings != null)
			for (used in ast.usings)
				parts.push("using " + used.path);
		for (fn in ast.functions)
			parts.push("function " + fn.name);
		if (ast.fields != null)
			for (field in ast.fields)
				parts.push("var " + field.name);
		for (decl in ast.classes)
			parts.push("class " + decl.name);
		for (decl in ast.interfaces)
			parts.push("interface " + decl.name);
		for (decl in ast.enums)
			parts.push("enum " + decl.name);
		for (decl in ast.abstracts)
			parts.push("abstract " + decl.name);
		for (decl in ast.aliases)
			parts.push("typedef " + decl.name);
		return parts.join(";");
	}

	/** Whether the program still has unit `unit`, whose reads `state` holds: a function, a field initializer or an inline constant. */
	/** Whether `module`'s state holds a record of what unit `unit` read. */
	static function hasUnitRecord(facts:DeclarationFacts, unit:String, module:String):Bool {
		var record = facts.unitRecord(facts.existing(FactAspect.Unit, unit));
		return record != null && record.module == module;
	}

	static function unitExists(unit:String, owners:Map<String, String>, state:ModuleState):Bool {
		// A generic owner's specialization stays while the program asks for it; its record goes with its methods.
		if (owners.exists(unit) || state.units.hasTyped(unit) || GeneratedNames.isOwnerSpecialization(unit))
			return true;
		if (StringTools.startsWith(unit, compiler.types.typing.TypingSession.INLINE_CONSTANT_PREFIX))
			return owners.exists(QualifiedName.parentOrEmpty(unit.substr(compiler.types.typing.TypingSession
				.INLINE_CONSTANT_PREFIX.length))
				+ ".new");
		var owner = InitializerUnit.ownerClass(unit);
		return owner != null && owners.exists(owner + ".new");
	}

	/** Why unit `unit` is typed again, for the invalidation report, when it read fact `aspect` of `name`, which changed. */
	static function readReason(unit:String, aspect:FactAspect, name:String):{kind:InvalidationKind,
		via:Null<String>} return switch aspect {
			case Body if (name == unit): {kind: BodyChanged, via: null};
			case Signature if (name == unit): {kind: SignatureChanged, via: null};
			case OwnerBody: {kind: GenericOrigin, via: "owner-body"};
			case Body: {kind: GenericOrigin, via: "body"};
			case Signature: {kind: DependencySignature, via: null};
			case Unit: {kind: DependencySignature, via: "unit"};
			case Initializer: {kind: DependencySignature, via: "initializer"};
			case Shape: {kind: StructuralDependency, via: "shape"};
			case GenericMembers: {kind: StructuralDependency, via: "generic-members"};
			case ClassField: {kind: StructuralDependency, via: "field"};
			case Members: {kind: StructuralDependency, via: "members"};
			case Kind: {kind: StructuralDependency, via: "kind"};
			case TypeKind: {kind: StructuralDependency, via: "type-kind"};
			case Case: {kind: StructuralDependency, via: "case"};
			case WireShape: {kind: StructuralDependency, via: "wire-shape"};
			case WireAliases: {kind: StructuralDependency, via: "wire-aliases"};
			case Purity | NoReturn: {kind: PurityDependency, via: null};
			case Snapshot: {kind: SourceRevision, via: "default-argument"};
			case Location: {kind: SourceRevision, via: "location"};
		};

	/** `imported` with each type an import names through another name (`ProgramNames.otherNameTargets`) named as its target. */
	static function followOtherNames(imported:Map<String, String>, targets:Map<String, String>):Map<String, String> {
		if (Maps.isEmpty(targets))
			return imported;
		var moved = [for (name => declaration in imported) if (targets.exists(declaration)) name];
		for (name in moved) {
			var declaration = imported.get(name);
			if (declaration != null) {
				var target = targets.get(declaration);
				if (target != null)
					imported.set(name, target);
			}
		}
		return imported;
	}

	static function typedAtCurrentRevision(state:Null<ModuleState>, name:String):Bool
		return state != null
			&& state.units.hasTyped(name)
			&& state.units.typedAt(name) == state.revision
			&& (state.units.hasIr(name) || state.units.irPending(name));

	static function invalidate(invalid:Map<String, Bool>, reasons:Null<Map<String, Array<InvalidationReason>>>,
			artifact:String, kind:InvalidationKind,
			cause:String, ?causeId:String, ?via:String):Void {
		invalid.set(artifact, true);
		if (reasons == null)
			return;
		var entries = reasons.get(artifact);
		if (entries == null) {
			entries = [];
			reasons.set(artifact, entries);
		}
		for (entry in entries)
			if (entry.kind == kind && entry.cause == cause && entry.causeId == causeId && entry.via == via)
				return;
		entries.push({
			kind: kind,
			cause: cause,
			causeId: causeId,
			via: via
		});
	}

	static function orderedInvalidations(reasons:Map<String, Array<InvalidationReason>>):Array<InvalidatedArtifact> {
		var names = [for (name in reasons.keys()) name];
		names.sort(Reflect.compare);
		var result:Array<InvalidatedArtifact> = [];
		for (name in names) {
			var list = reasons.get(name);
			if (list != null) {
				var resolvedReasons:Array<InvalidationReason> = list;
				result.push({artifact: name, reasons: resolvedReasons});
			}
		}
		return result;
	}

}
