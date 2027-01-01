package compiler.semantic;

import compiler.core.HostEnv;
import compiler.core.QualifiedName;
import compiler.core.HostGc;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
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
import compiler.semantic.ScannedDependencies.StoredReferences;
import std.time.Clock;

private typedef CanonicalModuleJob = {
	final name:String;
	final ast:AstProgram;
	final importedTypes:Map<String, String>;
	final packageTypes:Null<Array<Map<String, String>>>;
	final weight:Int;
	final leftOut:Array<compiler.semantic.TargetOnly.LeftOutDeclaration>;
	final revision:Int;

	/** The module's file where its declarations are printed, so the job that canonicalizes it drafts its prints too; else null. */
	var ?draftSource:Null<compiler.core.Source.SourceFile>;

	/** For a draft: what `commitCanonicalModule` compares with, the scope before, and whether it may be compared. */
	var ?draftBefore:Null<compiler.semantic.DeclarationPrints.ModulePrints>;
	var ?draftScope:String;
	var ?draftScopeComparable:Bool;
}

typedef AssemblyModuleSlice = {
	final aliasStart:Int;
	final aliasCount:Int;
	final enumStart:Int;
	final enumCount:Int;
	final abstractStart:Int;
	final abstractCount:Int;
	final dimensionStart:Int;
	final dimensionCount:Int;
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
	final unitScopes:UnitScopeTable;
	final moduleSlices:SymbolMap<AssemblyModuleSlice>;
	final functions:Array<AstFunction>;
	final programFunctions:Array<AstFunction>;
	final typeAliases:Array<compiler.syntax.Ast.AstTypeAlias>;
	final enums:Array<compiler.syntax.Ast.AstEnum>;
	final abstracts:Array<compiler.syntax.Ast.AstAbstract>;
	final dimensions:Array<compiler.syntax.Ast.AstDimension>;
	final interfaces:Array<compiler.syntax.Ast.AstInterface>;
	final classes:Array<AstClass>;
	final owners:Map<String, String>;
	final interfaceModules:Map<String, String>;
	final enumModules:Map<String, String>;
	final canonicalGeneratedByModule:SymbolMap<Array<String>>;
	final canonicalGeneratedMap:Map<String, Map<String, Bool>>;
	final derived:Array<String>;
	final derivedClasses:Map<String, AstClass>;
	final derivedMethodsByClass:SymbolMap<Array<AstFunction>>;
	final derivedMethodsByEnum:SymbolMap<Array<AstFunction>>;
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

	/** What `canonicalProgram` changed of the program the last build assembled, when it was made from that one. */
	@:optional var canonicalDelta:Null<compiler.semantic.WarmLineage.CanonicalDelta>;

	var functions:Array<AstFunction>;

	/**
	 * Of `functions`, those made from other declarations (an implicit constructor, an interface variable's accessor): the rest are
	 * their modules' own (`CanonicalModule.functions`).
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

	/**
	 * The modules a class of which is to be typed again as a declaration (`UnitKind.Declaration`): its declaration read a fact that
	 * changed since it was typed. Null when the build did not check its units against what changed (a first build).
	 */
	final ?invalidDeclarations:Null<Map<String, Bool>>;

	/** Whether the declarations restored with the modules hold, but for the edited modules' and `invalidDeclarations`. */
	final ?restoredDeclarationsValid:Bool;

	/**
	 * When true, `canonicalProgram` holds only the eagerly parsed/canonicalized modules on a restarted build whose edits changed no
	 * declaration but functions (ADR 0025, F5.2/F5.3 — including 0-file settled restarts where all modules stay lazy): the
	 * edited modules and those that read a changed function. `materializeName` / `materializeAll` demand-load the others on lookup
	 * misses.
	 */
	final ?lazyRestart:Bool;

	final ?materializeName:(SemanticProgram, String) -> Void;
	final ?materializeAll:(SemanticProgram) -> Void;
	final ?materializeProgram:() -> AstProgram;
	final selected:Map<String, Bool>;

	/**
	 * Everything the program reaches, as a fresh build's demand walk does, when an edit can have stopped it reaching a library
	 * body (`DemandedBodies`, whole); null when it cannot have, and the bodies the program had are all still reached.
	 */
	final wholeReach:Null<Map<String, Bool>>;

	/**
	 * In a build whose first bodies compilation units gave, which hold more than it reaches: the walk `wholeReach` is the result of,
	 * which typing follows on from; else null.
	 */
	final unitsReach:Null<compiler.compilation.ProgramUnits.RestoredReach>;

	/**
	 * When `wholeReach` is null: everything the program reaches as a whole walk finds it, when the session's record of the demand walk
	 * tells it (`DemandedBodies.holdsAfter`); else null.
	 */
	final knownReach:Null<Map<String, Bool>>;

	/**
	 * Whether a changed body names less than its last scan found though the demand walk was kept (`DemandedBodies.keepsFirsts`): typed
	 * code can have stopped reaching a unit all the same, which the prune finds from what its units give (`ProgramUnits`).
	 */
	final namedLess:Bool;

	/**
	 * The modules a declaration the demand walk follows changed in though the walk was kept (`DemandedBodies.followAgain`), whose
	 * classes the mark of the program's units follows again too (`ProgramUnits.declareAgain`).
	 */
	final declarationsFollowedAgain:Array<String>;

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
	final unitScopes:UnitScopeTable;

	final aliasSetupMs:Float;
	final canonicalizationMs:Float;
	final contributionReuseMs:Float;
	final contributionRebuildMs:Float;
	final invalidationMs:Float;
	final allocatedBytes:Float;

	/** How many bodies the demand walk read to learn what they name (`DemandedBodies`); the others it followed by a kept scan. */
	final scannedBodies:Int;
}

/** Canonicalizes reachable declarations and selects the units to type again: those that read a fact that changed. */
class SemanticAssembly {
	/**
	 * In place of the roots of the last demand walk (`LastBuild.demandRoots`) after one that could not read a changed body: no
	 * program's roots are this, so the next walk follows all the program reaches.
	 */
	static inline final UNREAD_BODIES = "unread bodies";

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
			unitsReach: null,
			knownReach: null,
			declarationsFollowedAgain: [],
			namedLess: false,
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
			staticExtensions: StaticExtensionTable.empty(),
			unitScopes: UnitScopeTable.empty(),
			aliasSetupMs: result.aliasSetupMs,
			canonicalizationMs: result.canonicalizationMs,
			contributionReuseMs: result.contributionReuseMs,
			contributionRebuildMs: result.contributionRebuildMs,
			invalidationMs: result.invalidationMs,
			allocatedBytes: result.allocatedBytes,
			scannedBodies: result.scannedBodies
		};

	/** `lowers`: the build lowers what it types, so what lowering calls is typed with it (`DemandedBodies`). */
	public static function run(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>,
			names:Array<String>, lowers:Bool, refreshUnchangedModules:Bool = true,
			?ensureParsed:(Array<ModuleState>) -> Void):SemanticAssemblyResult {
		var startedAt = Clock.unixTime() * 1000.0;
		var facts = context.state.declarationFacts;
		facts.beginBuild(context.options.checkReuse, context.session != null || !context.state.buildsFromNothing());
		var tracksIncremental = facts.tracksIncremental;
		var syntaxResolutions = new compiler.types.typing.SyntaxResolutions();
		// A session a query store started keeps what typing made of a module the store holds, as if it had typed it.
		var missing:Map<Int, compiler.semantic.DeclarationFacts.LostUnit> = [];
		context.state.storedModules.restore(context.state, names, rollbackModules, missing,
			context.forceDemandUnits);
		var allocatedAtStart = HostGc.allocatedBytes();
		var contributionReuseMs = 0.0, contributionRebuildMs = 0.0;
		var modules = context.state.modules;
		var functions:Array<AstFunction> = [],
			programFunctions:Array<AstFunction> = [],
			typeAliases:Array<compiler.syntax.Ast.AstTypeAlias> = [],
			enums:Array<compiler.syntax.Ast.AstEnum> = [],
			abstracts:Array<compiler.syntax.Ast.AstAbstract> = [],
			dimensions:Array<compiler.syntax.Ast.AstDimension> = [],
			interfaces:Array<compiler.syntax.Ast.AstInterface> = [],
			classes:Array<compiler.syntax.Ast.AstClass> = [],
			owners:Map<String, String> = [],
			interfaceModules:Map<String, String> = [],
			enumModules:Map<String, String> = [],
			generatedByModule:Map<String, Map<String, Bool>> = [];
		// The names every module sees, kept while the modules give the same (`ProgramNames`).
		var previousNames = context.state.programNames.kept(0),
			programNames = programNames(context, names),
			staticExtensions = programNames.staticExtensions,
			unitScopes = programNames.unitScopes,
			session = context.state,
			scope = context.session,
			lastUnitCheck = scope == null ? null : scope.unitCheck;
		if (session.lastBuild.aliasUniverse != programNames.universe) {
			session.lastBuild.aliasUniverse = programNames.universe;
			session.lastBuild.aliasUniverseRevision = facts.revision;
		}
		var aliasRevision = session.lastBuild.aliasUniverseRevision;
		var aliasSlot = session.aliasUniverse.slotFor(0);
		session.aliasUniverse.put(session.queries, 0, programNames.universe);
		var aliasRead = compiler.query.QueryKind.QueryRead.of(session.aliasUniverse.index, aliasSlot);
		function canonicalReads(moduleId:Int):Array<Int> {
			var reads = [aliasRead];
			if (session.inputs.sources.peek(moduleId) != null)
				reads.push(compiler.query.QueryKind.QueryRead.of(session.inputs.sources.index, moduleId));
			return reads;
		}
		function printReads(moduleId:Int):Array<Int> {
			var reads = [
				compiler.query.QueryKind.QueryRead.of(session.canonicalModules.index,
					session.canonicalModules.slotFor(moduleId))
			];
			if (session.inputs.sources.peek(moduleId) != null)
				reads.push(compiler.query.QueryKind.QueryRead.of(session.inputs.sources.index, moduleId));
			return reads;
		}
		var universeDigest = programNames.universeDigest;
		var sameRestoredUniverse = session.storedModules.sameRestoredUniverse(session, entryModule, universeDigest);
		var canReuseRestoredDeclarations = session.storedModules.canReuseDeclarationsOnRestart(session, names,
			entryModule, context.nativeLayoutTarget(), universeDigest);
		var arriving = tracksIncremental ? moduleSetFacts(session, facts, previousNames, programNames) : null;
		// What a type's `@:using` resolves to is not in the type's declaration, which is all its readers' records hold of it.
		if (tracksIncremental)
			for (name => extended in staticExtensions.extendedTypes) {
				var state = modules.get(name), previousKey = state == null ? "" : state.staticExtensionKey();
				if (previousKey != "" && previousKey != staticExtensions.keyOfModule(name))
					for (type in extended)
						facts.changed(facts.id(FactAspect.Shape, type));
			}
		// Whether this build's edits can have stopped the program reaching a library body it reached: a module left, a module's
		// static extensions changed, a library declares a function it did not, or a changed body or declaration gives less
		// than it gave (below). A build whose restored code may use what nothing typed walks whole as well.
		var reachMayDrop = context.state.storedModules.mayReachUntyped();
		// The modules a declaration that is no function changed in (`PrintsUpdate.beyondFunctions`), and the libraries any
		// declaration changed in: the demand walk follows their declarations again (`DemandedBodies.followAgain`).
		var declarationsAgain:Array<String> = [];
		var previousOrder = previousNames != null ? previousNames.moduleOrder
			: (session.lastBuild.moduleOrder.length > 0 ? session.lastBuild.moduleOrder : null);
		if (previousOrder != null
			&& !(previousNames != null ? previousNames.sameModules(programNames)
			: compiler.compilation.SessionState.sameDependencies(previousOrder, programNames.moduleOrder))) {
			var now = new SymbolMap<Bool>();
			for (name in programNames.moduleOrder)
				now.set(SymbolTable.intern(name), true);
			for (name in previousOrder)
				if (!now.exists(SymbolTable.known(name)))
					reachMayDrop = true;
		}
		var aliasesPreparedAt = Clock.unixTime() * 1000.0;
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
				for (en in moduleDecls.enums) {
					session.declarationOwners.claim(en.name, name);
					enumModules.set(en.name, name);
				}
				for (iface in moduleDecls.interfaces) {
					session.declarationOwners.claim(iface.name, name);
					interfaceModules.set(iface.name, name);
				}
			}
		}
		var reuseRestartEligible = !context.options.checkReuse && (lowers || context.allowRestoredHeaders)
			&& !refreshUnchangedModules
			&& !context.livePatching && !context.describesRuntimeAbi() && !context.tolerateUnresolved
			&& !context.typesStaticInitializers;
		// An analysis that audits allocation needs the typed implementations of its islands.
		if (!lowers && reuseRestartEligible)
			for (name in names) {
				var module = modules.get(name);
				if (module != null && !module.source.isStandardLibrarySource && module.source.text.contains("@:noGc")) {
					reuseRestartEligible = false;
					break;
				}
			}
		var canTryLazy = reuseRestartEligible
			&& canReuseRestoredDeclarations && ensureParsed != null && arriving == null
			&& demandRoots == session.lastBuild.demandRoots && !reachMayDrop
			&& facts.declarationsChangedAt < facts.buildRevision
			&& (lastUnitCheck == null || lastUnitCheck.pending.length == 0);
		var eagerLower = lowers && (context.eagerUnitLowering || context.savesUnitsAfterTables != null
			|| entryModule == compiler.modules.ModuleReachability.NO_ENTRY);
		var restoredHeaders:Null<Map<String, Bool>> = null;
		if (context.allowRestoredHeaders && !context.options.checkReuse && sameRestoredUniverse
			&& !context.tolerateUnresolved) {
			restoredHeaders = [];
			var excludedFull = context.fullBodyModules;
			for (name in names) {
				var state = modules.get(name);
				if (state == null || state.ast != null)
					continue;
				if (arriving != null && arriving.get(SymbolTable.known(name)) == true)
					continue;
				if (state.lastGoodRevision != state.revision || state.outline == null || state.typedDeclarations == null
					|| state.embeddedInputs.length > 0 || facts.prints.of(name) == null
					|| state.staticExtensionKey() != staticExtensions.keyOfModule(name))
					continue;
				if (excludedFull != null && excludedFull.exists(name))
					continue;
				if (lowers && state.units.anyPending())
					continue;
				if (eagerLower && hasDeferredWithoutIr(state))
					continue;
				restoredHeaders.set(name, true);
			}
			context.restoredHeaders = restoredHeaders;
		}
		var lazySet = new SymbolMap<Bool>();
		if (canTryLazy) {
			for (name in names) {
				var state = modules.get(name);
				if (state == null || state.ast != null)
					continue;
				var keptCanonical = session.canonicalOf(name);
				if (keptCanonical != null && keptCanonical.validFor(state.revision, aliasRevision))
					continue;
				if (state.lastGoodRevision == state.revision && state.outline != null
					&& state.typedDeclarations != null
					&& state.staticExtensionKey() == staticExtensions.keyOfModule(name))
					lazySet.set(SymbolTable.intern(name), true);
			}
		}
		var lazyActive = !lazySet.isEmpty();
		if (ensureParsed != null) {
			var unparsed:Array<ModuleState> = [];
			for (name in names) {
				if (lazySet.exists(SymbolTable.known(name)))
					continue;
				var state = modules.get(name);
				if (state == null || state.ast != null)
					continue;
				var keptCanonical = session.canonicalOf(name);
				if (keptCanonical != null && keptCanonical.validFor(state.revision, aliasRevision))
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
		var prints:Map<String, DeclarationPrints> = [];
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
				weight: state.source.text.byteLength(),
				leftOut: state.leftOut,
				revision: state.revision
			};
		}
		session.canonicalProvider.compute = (db, moduleId) -> {
			var modName = session.inputs.moduleName(moduleId);
			var modState = modules.get(modName);
			if (modState == null)
				throw new InternalError('missing module "$modName" while canonicalizing on demand');
			var parseFn = ensureParsed;
			if (modState.ast == null && parseFn != null) {
				parseFn([modState]);
				modState = modules.get(modName);
				if (modState == null)
					throw new InternalError('missing module "$modName" after lazy parse');
			}
			session.aliasUniverse.get(db, 0);
			if (session.inputs.sources.peek(moduleId) != null)
				db.get(session.inputs.sources, moduleId);
			return canonicalizeModule(makeCanonicalJob(modName, modState), programNames, requireNameIndex(),
				aliasRevision);
		};
		function runCanonicalJobs(batch:Array<CanonicalModuleJob>):Array<Null<CanonicalModule>> {
			var batchResults:Array<Null<CanonicalModule>> = [];
			if (batch.length == 0)
				return batchResults;
			batchResults.resize(batch.length);
			var resolvedIndex:ProgramNameIndex = requireNameIndex();
			var threads = batch.length >= 4 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1) {
				// Drafts read the facts' names from the workers, which must not be the first to load them.
				facts.ensureLoaded();
				// Schedule largest modules first (LPT) with chunk=1 so big files start early and never form straggler tails.
				var order = [for (index in 0...batch.length) index];
				order.sort((left, right) -> batch[right].weight - batch[left].weight);
				var buildersLock = new std.thread.Mutex(), draftsLock = new std.thread.Mutex();
				var builders:Array<compiler.syntax.AstBody.AstBodyBuilder> = [];
				compiler.core.Parallel.forEachWith(batch.length, threads, () -> {
					var builder = new compiler.syntax.AstBody.AstBodyBuilder();
					buildersLock.acquire();
					builders.push(builder);
					buildersLock.release();
					{builder: builder, draftIndex: new DeclarationPrints.DraftIndex()};
				}, (slot, worker) -> {
					var index = order[slot];
					var built = canonicalizeModule(batch[index], programNames, resolvedIndex, aliasRevision,
						worker.builder),
						source = batch[index].draftSource;
					batchResults[index] = built;
					if (source != null) {
						var job = batch[index],
							draft = DeclarationPrints.draft(facts, job.draftBefore, built.contribution(),
								job.draftScopeComparable == true && job.draftScope == built.scope, source,
								worker.draftIndex);
						draftsLock.acquire();
						prints.set(batch[index].name, draft);
						draftsLock.release();
					}
				}, 1);
				for (builder in builders)
					builder.release();
			} else {
				var bodyBuilder = new compiler.syntax.AstBody.AstBodyBuilder();
				for (index in 0...batch.length)
					batchResults[index] = canonicalizeModule(batch[index], programNames, resolvedIndex,
						aliasRevision, bodyBuilder);
				bodyBuilder.release();
			}
			return batchResults;
		}
		var missingBeforePrints = false, addedFunctions:Map<String, Bool> = [];
		function isArriving(name:String):Bool {
			var arrivingMap = arriving;
			return arrivingMap != null && arrivingMap.get(SymbolTable.known(name)) == true;
		}
		// Whether a canonicalized module's declarations are printed again, against `owned`, the prints it has.
		function printsAgain(state:ModuleState, owned:Null<compiler.semantic.DeclarationPrints.ModulePrints>):Bool
			return context.options.checkReuse || !sameRestoredUniverse || owned == null
				|| state.lastGoodRevision != state.revision;
		function scopeBefore(state:ModuleState, previousCanonical:Null<CanonicalModule>):String
			return previousCanonical != null ? previousCanonical.scope : state.canonicalScope();
		function scopeComparable(previousCanonical:Null<CanonicalModule>, previousScope:String):Bool
			return (previousCanonical != null && previousCanonical.aliasRevision == aliasRevision)
				|| (sameRestoredUniverse && previousScope != "");
		// What `commitCanonicalModule` will print is printed by the worker that canonicalizes it, decided here on this thread.
		function planDraft(job:CanonicalModuleJob, state:ModuleState, previousCanonical:Null<CanonicalModule>):Void {
			if (!tracksIncremental || context.session == null)
				return;
			var arrivingNow = isArriving(job.name), owned = arrivingNow ? null : facts.prints.of(job.name);
			if (!printsAgain(state, owned))
				return;
			var previousScope = scopeBefore(state, previousCanonical);
			job.draftSource = state.source;
			job.draftBefore = arrivingNow ? null : (owned ?? facts.prints.validationOf(job.name));
			job.draftScope = previousScope;
			job.draftScopeComparable = scopeComparable(previousCanonical, previousScope);
		}
		// Pass the cache explicitly. Lazy callbacks can outlive typing and must not capture it.
		function commitCanonicalModule(name:String, state:ModuleState, built:CanonicalModule,
				?resolutions:compiler.types.typing.SyntaxResolutions, alreadyStored:Bool = false):Void {
			var id = session.inputs.moduleId(name);
			if (!tracksIncremental) {
				if (!alreadyStored)
					session.canonicalModules.put(session.queries, id, built);
				return;
			}
			var previousCanonical = alreadyStored ? null : session.canonicalModules.kept(id);
			var arrivingNow = isArriving(name),
				owned = arrivingNow ? null : facts.prints.of(name),
				before = arrivingNow ? null : (owned ?? facts.prints.validationOf(name)),
				previousScope = scopeBefore(state, previousCanonical),
				sameScope = previousScope == built.scope && scopeComparable(previousCanonical, previousScope);
			if (before == null)
				missingBeforePrints = true;
			if (!alreadyStored)
				session.canonicalModules.put(session.queries, id, built, canonicalReads(id));
			var currentSession = context.session;
			if (currentSession != null) {
				var reads = printReads(id);
				if (printsAgain(state, owned)) {
					var draft = prints.get(name);
					prints.remove(name);
					var update = draft != null ? draft.commit(state.source) : DeclarationPrints.update(facts, before,
						built.contribution(), sameScope, state.source, resolutions);
					facts.prints.set(name, update.prints, reads);
					for (added in update.addedFunctions)
						addedFunctions.set(added, true);
					// The walk starts from every function of the project's own modules, and from a library's only where it is reached.
					if (before != null && (update.beyondFunctions || (update.changed && state.packageCode))) {
						if (update.addedFunctions.length > 0 && state.packageCode)
							reachMayDrop = true;
						else
							declarationsAgain.push(name);
					}
				} else if (owned != null) {
					facts.prints.recordDerived(name, owned, reads);
				}
				if (state.canonicalScope() != built.scope) {
					var writable = context.state.writableState(name, rollbackModules);
					currentSession.moduleRecord(writable).canonicalScope = built.scope;
				}
			}
		}
		var jobs:Array<CanonicalModuleJob> = [],
			jobIndexForName:Array<Int> = [],
			rebuiltIndices:Array<Int> = [];
		jobIndexForName.resize(names.length);
		var rebuildPrepStartedAt = Clock.unixTime() * 1000.0;
		for (i in 0...names.length) {
			var name = names[i];
			if (token != null)
				token.check();
			if (lazySet.exists(SymbolTable.known(name))) {
				jobIndexForName[i] = -1;
				continue;
			}
			var state = modules.get(name);
			if (state == null) {
				jobIndexForName[i] = -1;
				continue;
			}
			var id = session.inputs.moduleId(name), keptCanonical = session.canonicalModules.kept(id);
			if (keptCanonical != null && keptCanonical.validFor(state.revision, aliasRevision)) {
				session.canonicalModules.put(session.queries, id, keptCanonical);
				jobIndexForName[i] = -1;
				continue;
			}
			jobIndexForName[i] = jobs.length;
			rebuiltIndices.push(i);
			var job = makeCanonicalJob(name, state);
			planDraft(job, state, keptCanonical);
			jobs.push(job);
		}
		var results = runCanonicalJobs(jobs);
		if (jobs.length > 0)
			contributionRebuildMs += Clock.unixTime() * 1000.0 - rebuildPrepStartedAt;
		// Commit eager canonical modules first so DeclarationPrints updates are visible before deciding whether to stay lazy.
		for (i in 0...names.length) {
			var name = names[i];
			if (token != null)
				token.check();
			if (lazySet.exists(SymbolTable.known(name)))
				continue;
			var state = modules.get(name);
			if (state == null)
				continue;
			var jobIndex = jobIndexForName[i];
			if (jobIndex >= 0) {
				var built = results[jobIndex];
				if (built != null)
					commitCanonicalModule(name, state, built, syntaxResolutions);
			} else {
				var keptCanonical = session.canonicalOf(name);
				if (keptCanonical != null) {
					var id = session.inputs.moduleId(name);
					var arrivingMap = arriving;
					if (arrivingMap != null && arrivingMap.get(SymbolTable.known(name)) == true) {
						facts.prints.set(name,
							DeclarationPrints.update(facts, null, keptCanonical.contribution(), false,
							state.source, syntaxResolutions).prints,
							printReads(id));
					} else if (context.session != null && !facts.prints.isDerivedCurrent(name)) {
						var held = facts.prints.of(name);
						facts.prints.set(name,
							DeclarationPrints.update(facts, held, keptCanonical.contribution(), held != null,
							state.source, syntaxResolutions).prints,
							printReads(id));
					}
				}
			}
		}
		// Parses and canonicalizes `loading`, modules held lazily, which are the build's as any other from then on.
		function loadModules(loading:Array<String>):Void {
			var startedAt = Clock.unixTime() * 1000.0,
				parseFn = ensureParsed,
				unparsed:Array<ModuleState> = [],
				loadJobs:Array<CanonicalModuleJob> = [];
			for (name in loading) {
				lazySet.remove(SymbolTable.known(name));
				var state = modules.get(name);
				if (state != null && state.ast == null)
					unparsed.push(state);
			}
			if (parseFn != null && unparsed.length > 0)
				parseFn(unparsed);
			for (name in loading) {
				var state = modules.get(name);
				if (state != null) {
					var job = makeCanonicalJob(name, state);
					planDraft(job, state, session.canonicalModules.kept(session.inputs.moduleId(name)));
					loadJobs.push(job);
				}
			}
			var loaded = runCanonicalJobs(loadJobs);
			for (index in 0...loadJobs.length) {
				var name = loadJobs[index].name, state = modules.get(name), built = loaded[index];
				if (state != null && built != null)
					commitCanonicalModule(name, state, built, syntaxResolutions);
			}
			contributionRebuildMs += Clock.unixTime() * 1000.0 - startedAt;
		}
		// If we cannot stay lazy, eagerly parse and canonicalize all remaining lazy modules and proceed on the eager path.
		function materializeAllEager():Void {
			var remaining = [for (name in names) if (lazySet.exists(SymbolTable.known(name))) name];
			if (remaining.length > 0)
				loadModules(remaining);
		}
		// Decide whether we can stay lazy: no declaration changed but functions a restart follows to what read them
		// (`onlyFunctionsChanged`), no reach drop, and all eager modules have restored prints and unchanged static extensions.
		var declarationsChanged = facts.declarationsChangedAt >= facts.buildRevision,
			editedModules = lazyActive ? [for (name in names) if (!lazySet.exists(SymbolTable.known(name))) name] : [],
			readerDeclarations:Map<String, Bool> = [];
		var stayLazy = lazyActive && !missingBeforePrints && !reachMayDrop && declarationsAgain.length == 0
			&& (!declarationsChanged
			|| onlyFunctionsChanged(facts, editedModules, addedFunctions, session.canonicalOf));
		// What read a changed function is typed again, wherever it is: its module is loaded with the edited ones.
		if (stayLazy && declarationsChanged) {
			var readers = changedReaders(facts, unitsToCheck(facts, lastUnitCheck, names), modules);
			readerDeclarations = readers.declarations;
			if (restoredHeaders != null) {
				for (name in readers.modules.keys())
					restoredHeaders.remove(name);
				for (name in readers.declarations.keys())
					restoredHeaders.remove(name);
			}
			loadModules([for (name in names)
				if (readers.modules.exists(name) && lazySet.exists(SymbolTable.known(name))) name]);
		}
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
				var keptDecls = state.lastGoodRevision == state.revision && !readerDeclarations.exists(name)
					? state.typedDeclarations : null;
				if (keptDecls != null) {
					if (compiler.compilation.FrontendTypingPhase.hasMissingBootIr(context.state, keptDecls.classes)) {
						stayLazy = false;
						break;
					}
					dynamicMethodCount +=
						compiler.compilation.FrontendTypingPhase.countDynamicMethods(keptDecls.classes);
				} else if (!lazySet.exists(SymbolTable.known(name)) && !anyEagerStaticInit) {
					if (state.typedDeclarations != null
						&& compiler.compilation.FrontendTypingPhase
						.hasAnyStaticInitializer(state.typedDeclarations.classes))
						anyEagerStaticInit = true;
					else {
						var canonical = session.canonicalOf(name);
						if (canonical != null)
							for (cls in canonical.classes) {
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
			}
			if (stayLazy && dynamicMethodCount > 0
				&& compiler.compilation.FrontendTypingPhase.hasMissingDynamicMethodCount(context.state,
				dynamicMethodCount))
				stayLazy = false;
			if (stayLazy && anyEagerStaticInit)
				for (name in names)
					if (lazySet.exists(SymbolTable.known(name))) {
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
				if (!lazySet.exists(SymbolTable.known(name))) {
					var state = modules.get(name);
					if (state != null && state.staticExtensionKey() != ""
						&& state.staticExtensionKey() != staticExtensions.keyOfModule(name)) {
						stayLazy = false;
						break;
					}
				}
		// The edited bodies' purity answers (ADR 0025 F5.3): one that moves types its readers again, which can be in any module.
		var strictBodies = !context.bodyLoading.parsesHeaders();
		if (stayLazy) {
			var purity = context.state.purity;
			stayLazy = purity.updateRestored(editedModules, addedFunctions,
				name -> programNames.moduleDeclaring(name, module -> modules.exists(module)),
				name -> session.queries.untracked(() -> session.canonicalModules.get(session.queries,
				session.inputs.moduleId(name))), strictBodies);
		}
		// Materialize any lazy module whose class/interface is inherited by an eager class so derived methods are exact.
		if (stayLazy) {
			var depQueue:Array<String> = [];
			function enqueueType(type:Null<AstType>):Void
				switch type {
					case NamedType(target) | AppliedType(target, _):
						var targetMod = programNames.declarationModule(target);
						if (targetMod != null && lazySet.exists(SymbolTable.known(targetMod)))
							depQueue.push(targetMod);
					default:
				}
			for (name in names) {
				if (lazySet.exists(SymbolTable.known(name)))
					continue;
				var canonical = session.canonicalOf(name);
				if (canonical == null)
					continue;
				for (cls in canonical.classes) {
					enqueueType(cls.base);
					for (iface in cls.interfaces)
						enqueueType(iface);
				}
			}
			while (depQueue.length > 0) {
				var depMod = depQueue.pop();
				if (depMod == null)
					continue;
				var depModSym = SymbolTable.known(depMod);
				if (!lazySet.exists(depModSym))
					continue;
				lazySet.remove(depModSym);
				var depState = modules.get(depMod);
				if (depState == null)
					continue;
				var depBuilt = session.canonicalModules.get(session.queries, session.inputs.moduleId(depMod));
				depState = modules.get(depMod);
				if (depState == null)
					continue;
				commitCanonicalModule(depMod, depState, depBuilt, syntaxResolutions, true);
				for (cls in depBuilt.classes) {
					enqueueType(cls.base);
					for (iface in cls.interfaces)
						enqueueType(iface);
				}
				for (iface in depBuilt.interfaces)
					for (base in iface.bases)
						enqueueType(base);
			}
			if (lazySet.isEmpty())
				stayLazy = false;
		}
		if (lazyActive && !stayLazy) {
			if (declarationsChanged && restoredHeaders != null) {
				var readers = changedReaders(facts, unitsToCheck(facts, lastUnitCheck, names), modules);
				for (name in readers.modules.keys())
					restoredHeaders.remove(name);
				for (name in readers.declarations.keys())
					restoredHeaders.remove(name);
			}
			materializeAllEager();
			lazyActive = false;
		}
		var moduleSlices = new SymbolMap<AssemblyModuleSlice>();
		function collectContributions():Void {
			functions = [];
			programFunctions = [];
			typeAliases = [];
			enums = [];
			abstracts = [];
			dimensions = [];
			interfaces = [];
			classes = [];
			owners = [];
			interfaceModules = [];
			enumModules = [];
			generatedByModule = [];
			moduleSlices = new SymbolMap();
			for (i in 0...names.length) {
				var name = names[i];
				var contributionStartedAt = Clock.unixTime() * 1000.0;
				var cancelToken = token;
				if (cancelToken != null)
					cancelToken.check();
				var state = modules.get(name);
				if (state == null)
					continue;
				if (stayLazy && lazySet.exists(SymbolTable.known(name))) {
					claimStoredModule(name, state);
					contributionReuseMs += Clock.unixTime() * 1000.0 - contributionStartedAt;
					continue;
				}
				var canonical = session.canonicalOf(name);
				if (canonical == null)
					continue;
				var aliasStart = typeAliases.length,
					enumStart = enums.length,
					abstractStart = abstracts.length,
					dimensionStart = dimensions.length,
					interfaceStart = interfaces.length,
					classStart = classes.length,
					fnStart = functions.length,
					programFnStart = programFunctions.length;
				for (value in canonical.aliases)
					typeAliases.push(value);
				for (value in canonical.enums) {
					enums.push(value);
					enumModules.set(value.name, name);
				}
				for (value in canonical.abstracts)
					abstracts.push(value);
				for (value in canonical.dimensions)
					dimensions.push(value);
				for (value in canonical.interfaces) {
					interfaces.push(value);
					interfaceModules.set(value.name, name);
				}
				for (value in canonical.classes) {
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
				for (fn in canonical.functions) {
					functions.push(fn);
					owners.set(fn.name, name);
				}
				for (fn in canonical.programFunctions)
					programFunctions.push(fn);
				if (canonical.generated.length > 0)
					generatedByModule.set(name,
						[for (functionName in canonical.generated) functionName => true]);
				moduleSlices.set(SymbolTable.intern(name), {
					aliasStart: aliasStart,
					aliasCount: canonical.aliases.length,
					enumStart: enumStart,
					enumCount: canonical.enums.length,
					abstractStart: abstractStart,
					abstractCount: canonical.abstracts.length,
					dimensionStart: dimensionStart,
					dimensionCount: canonical.dimensions.length,
					interfaceStart: interfaceStart,
					interfaceCount: canonical.interfaces.length,
					classStart: classStart,
					classCount: canonical.classes.length,
					fnStart: fnStart,
					fnCount: canonical.functions.length,
					programFnStart: programFnStart,
					programFnCount: canonical.programFunctions.length
				});
				if (jobIndexForName[i] < 0)
					contributionReuseMs += Clock.unixTime() * 1000.0 - contributionStartedAt;
				else
					contributionRebuildMs += Clock.unixTime() * 1000.0 - contributionStartedAt;
			}
		}
		var prevSnap = context.session == null ? null : context.session.assemblySnapshot;
		var snapEligible = prevSnap != null && !stayLazy && !lazyActive && arriving == null && !missingBeforePrints
			&& prevSnap.entryModule == entryModule
			&& prevSnap.aliasRevision == aliasRevision
			&& compiler.compilation.SessionState.sameDependencies(prevSnap.moduleOrder, names);
		var canReuseSnap = snapEligible && prevSnap != null && facts.declarationsChangedAt <= prevSnap.builtAt;
		var canSpliceSnap = false;
		var changedClasses:Array<Int> = [],
			changedFunctions:Array<Int> = [];
		if (canReuseSnap && prevSnap != null) {
			for (idx in rebuiltIndices) {
				var name = names[idx],
					nameSym = SymbolTable.known(name),
					canonical = session.canonicalOf(name),
					slice = nameSym.isNone() ? null : prevSnap.moduleSlices.get(nameSym);
				if (canonical == null || slice == null) {
					canReuseSnap = false;
					break;
				}
				// An interface default method's body is copied into implementing classes by InterfaceDefaults.add.
				var hasInterfaceDefault = false;
				for (iface in canonical.interfaces)
					for (method in iface.methods)
						if (method.isDefault == true) {
							hasInterfaceDefault = true;
							break;
						}
				if (hasInterfaceDefault
					|| canonical.aliases.length != slice.aliasCount
					|| canonical.enums.length != slice.enumCount
					|| canonical.abstracts.length != slice.abstractCount
					|| canonical.dimensions.length != slice.dimensionCount
					|| canonical.interfaces.length != slice.interfaceCount
					|| canonical.classes.length != slice.classCount
					|| canonical.functions.length != slice.fnCount
					|| canonical.programFunctions.length != slice.programFnCount) {
					canReuseSnap = false;
					break;
				}
				for (j in 0...slice.classCount)
					if (canonical.classes[j].name != prevSnap.classes[slice.classStart + j].name) {
						canReuseSnap = false;
						break;
					}
				if (!canReuseSnap)
					break;
				for (fn in canonical.functions)
					if (prevSnap.owners.get(fn.name) != name) {
						canReuseSnap = false;
						break;
					}
				if (!canReuseSnap)
					break;
				var prevGen = nameSym.isNone() ? null : prevSnap.canonicalGeneratedByModule.get(nameSym);
				if (canonical.generated.length == 0) {
					if (prevGen != null) {
						canReuseSnap = false;
						break;
					}
				} else if (prevGen == null) {
					canReuseSnap = false;
					break;
				} else if (prevGen.length != canonical.generated.length) {
					canReuseSnap = false;
					break;
				} else {
					var sameGen = true;
					for (j in 0...prevGen.length)
						if (prevGen[j] != canonical.generated[j]) {
							sameGen = false;
							break;
						}
					if (!sameGen) {
						var prevGenSet = new SymbolMap<Bool>();
						for (genName in prevGen)
							prevGenSet.set(SymbolTable.intern(genName), true);
						for (genName in canonical.generated)
							if (!prevGenSet.exists(SymbolTable.known(genName))) {
								canReuseSnap = false;
								break;
							}
					}
					if (!canReuseSnap)
						break;
				}
			}
		}
		// Single-module member edit splice: when one module added, removed, or edited methods/fields on existing
		// non-struct classes without changing type declarations, inheritance, interfaces, or constructor signatures,
		// splice that module's declarations and function slice into `prevSnap` instead of re-collecting all modules.
		if (!canReuseSnap && snapEligible && prevSnap != null && rebuiltIndices.length == 1) {
			var idx = rebuiltIndices[0],
				name = names[idx],
				nameSym = SymbolTable.known(name),
				canonical = session.canonicalOf(name),
				slice = nameSym.isNone() ? null : prevSnap.moduleSlices.get(nameSym);
			if (canonical != null && slice != null
				&& canonical.aliases.length == slice.aliasCount
				&& canonical.enums.length == slice.enumCount
				&& canonical.abstracts.length == slice.abstractCount
				&& canonical.dimensions.length == slice.dimensionCount
				&& canonical.interfaces.length == slice.interfaceCount
				&& canonical.classes.length == slice.classCount
				&& slice.aliasCount == 0 && slice.enumCount == 0 && slice.interfaceCount == 0) {
				var ok = true;
				var defaultNames:Null<Map<String, Bool>> = null;
				for (j in 0...slice.classCount) {
					var nextCls = canonical.classes[j],
						prevCls = prevSnap.classes[slice.classStart + j],
						clsSym = SymbolTable.known(nextCls.name);
					if (nextCls.name != prevCls.name
						|| nextCls.isStruct == true || prevCls.isStruct == true
						|| !sameSimpleTypeList(nextCls.interfaces, prevCls.interfaces)
						|| !sameSimpleBase(nextCls.base, prevCls.base)
						|| DemandedBodies.kept(nextCls.metadata) != DemandedBodies.kept(prevCls.metadata)
						|| (!clsSym.isNone() && prevSnap.derivedMethodsByClass.exists(clsSym))) {
						ok = false;
						break;
					}
					var prevNew = hasDeclaredConstructor(prevCls),
						nextNew = hasDeclaredConstructor(nextCls);
					if (prevNew != nextNew) {
						ok = false;
						break;
					}
					if (nextNew
						&& facts.changedAfter(facts.id(FactAspect.Signature, nextCls.name + ".new"),
						prevSnap.builtAt)) {
						ok = false;
						break;
					}
					if (!Maps.isEmpty(prevSnap.defaultUnits)) {
						if (defaultNames == null) {
							defaultNames = [];
							for (unitName in prevSnap.defaultUnits.keys()) {
								if (unitName.contains("."))
									defaultNames.set(QualifiedName.last(unitName), true);
							}
						}
						var prevMethodSet = new Map<String, Bool>();
						for (m in prevCls.methods)
							prevMethodSet.set(m.name, true);
						var nextMethodSet = new Map<String, Bool>();
						for (m in nextCls.methods) {
							nextMethodSet.set(m.name, true);
							if (!prevMethodSet.exists(m.name) && defaultNames.exists(m.name)) {
								ok = false;
								break;
							}
						}
						if (ok)
							for (m in prevCls.methods)
								if (!nextMethodSet.exists(m.name) && defaultNames.exists(m.name)) {
									ok = false;
									break;
								}
					}
					if (!ok)
						break;
				}
				canSpliceSnap = ok;
			}
		}

		var derived:Array<String> = [],
			derivedClasses:Map<String, AstClass> = [],
			derivedMethodsByClass = new SymbolMap<Array<AstFunction>>(),
			derivedMethodsByEnum = new SymbolMap<Array<AstFunction>>(),
			derivedByModule:Map<String, Array<String>> = [],
			derivedStart = 0,
			defaultCopies:Map<String, String> = [],
			defaultUnits:Map<String, String> = [],
			keptClasses:Array<String> = [],
			implicitInitConstructors:Array<ImplicitInitConstructor> = [],
			canonicalizedAt = 0.0;

		function recordDerived(className:String, method:AstFunction, qualified:String, ownerMod:Null<String>):Void {
			var classSym = SymbolTable.intern(className);
			var classList = derivedMethodsByClass.get(classSym);
			if (classList == null) {
				classList = [];
				derivedMethodsByClass.set(classSym, classList);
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

		function recordDerivedEnum(enumName:String, method:AstFunction, qualified:String, ownerMod:Null<String>):Void {
			var enumSym = SymbolTable.intern(enumName);
			var enumList = derivedMethodsByEnum.get(enumSym);
			if (enumList == null) {
				enumList = [];
				derivedMethodsByEnum.set(enumSym, enumList);
			}
			enumList.push(method);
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

		var canonicalGeneratedByModule = new SymbolMap<Array<String>>();
		var canonicalGeneratedMap:Map<String, Map<String, Bool>> = [];
		if (canReuseSnap && prevSnap != null) {
			var reuseStartedAt = Clock.unixTime() * 1000.0;
			functions = prevSnap.functions;
			programFunctions = prevSnap.programFunctions;
			typeAliases = prevSnap.typeAliases;
			enums = prevSnap.enums;
			abstracts = prevSnap.abstracts;
			dimensions = prevSnap.dimensions;
			interfaces = prevSnap.interfaces;
			classes = prevSnap.classes;
			owners = prevSnap.owners.copy();
			interfaceModules = prevSnap.interfaceModules;
			enumModules = prevSnap.enumModules;
			canonicalGeneratedByModule = prevSnap.canonicalGeneratedByModule;
			canonicalGeneratedMap = prevSnap.canonicalGeneratedMap;
			generatedByModule = canonicalGeneratedMap.copy();
			moduleSlices = prevSnap.moduleSlices;
			derived = prevSnap.derived;
			derivedClasses = prevSnap.derivedClasses;
			derivedMethodsByClass = prevSnap.derivedMethodsByClass;
			derivedMethodsByEnum = prevSnap.derivedMethodsByEnum;
			derivedByModule = prevSnap.derivedByModule;
			derivedStart = prevSnap.derivedStart;
			defaultCopies = prevSnap.defaultCopies;
			defaultUnits = prevSnap.defaultUnits;
			keptClasses = prevSnap.keptClasses;
			implicitInitConstructors = prevSnap.implicitInitConstructors;
			for (idx in rebuiltIndices) {
				var name = names[idx],
					nameSym = SymbolTable.known(name),
					canonical = session.canonicalOf(name),
					slice = nameSym.isNone() ? null : prevSnap.moduleSlices.get(nameSym);
				if (canonical == null || slice == null)
					continue;
				if (slice.aliasCount > 0) {
					if (typeAliases == prevSnap.typeAliases)
						typeAliases = prevSnap.typeAliases.copy();
					for (j in 0...slice.aliasCount)
						typeAliases[slice.aliasStart + j] = canonical.aliases[j];
				}
				if (slice.enumCount > 0) {
					if (enums == prevSnap.enums)
						enums = prevSnap.enums.copy();
					for (j in 0...slice.enumCount) {
						var en = canonical.enums[j];
						var enSym = SymbolTable.known(en.name);
						var extra = enSym.isNone() ? null : prevSnap.derivedMethodsByEnum.get(enSym);
						if (extra != null)
							en = InterfaceDefaults.withEnumMethods(en, extra);
						enums[slice.enumStart + j] = en;
					}
				}
				if (slice.abstractCount > 0) {
					if (abstracts == prevSnap.abstracts)
						abstracts = prevSnap.abstracts.copy();
					for (j in 0...slice.abstractCount)
						abstracts[slice.abstractStart + j] = canonical.abstracts[j];
				}
				if (slice.dimensionCount > 0) {
					if (dimensions == prevSnap.dimensions)
						dimensions = prevSnap.dimensions.copy();
					for (j in 0...slice.dimensionCount)
						dimensions[slice.dimensionStart + j] = canonical.dimensions[j];
				}
				if (slice.interfaceCount > 0) {
					if (interfaces == prevSnap.interfaces)
						interfaces = prevSnap.interfaces.copy();
					for (j in 0...slice.interfaceCount)
						interfaces[slice.interfaceStart + j] = canonical.interfaces[j];
				}
				if (slice.classCount > 0) {
					if (classes == prevSnap.classes)
						classes = prevSnap.classes.copy();
					for (j in 0...slice.classCount) {
						var cls = canonical.classes[j];
						var clsSym = SymbolTable.known(cls.name);
						var extra = clsSym.isNone() ? null : prevSnap.derivedMethodsByClass.get(clsSym);
						if (extra != null) {
							cls = InterfaceFieldAccessors.withMethods(cls, extra);
							if (derivedClasses == prevSnap.derivedClasses)
								derivedClasses = prevSnap.derivedClasses.copy();
							derivedClasses.set(cls.name, cls);
						}
						classes[slice.classStart + j] = cls;
						changedClasses.push(slice.classStart + j);
					}
				}
				if (slice.fnCount > 0) {
					if (functions == prevSnap.functions)
						functions = prevSnap.functions.copy();
					for (j in 0...slice.fnCount)
						functions[slice.fnStart + j] = canonical.functions[j];
				}
				if (slice.programFnCount > 0) {
					if (programFunctions == prevSnap.programFunctions)
						programFunctions = prevSnap.programFunctions.copy();
					for (j in 0...slice.programFnCount) {
						programFunctions[slice.programFnStart + j] = canonical.programFunctions[j];
						changedFunctions.push(slice.programFnStart + j);
					}
				}
			}
			var nowMs = Clock.unixTime() * 1000.0;
			contributionReuseMs += nowMs - reuseStartedAt;
			canonicalizedAt = nowMs;
		} else if (canSpliceSnap && prevSnap != null) {
			var reuseStartedAt = Clock.unixTime() * 1000.0;
			var idx = rebuiltIndices[0],
				name = names[idx],
				nameSym = SymbolTable.known(name),
				canonical = session.canonicalOf(name),
				slice = nameSym.isNone() ? null : prevSnap.moduleSlices.get(nameSym);
			if (canonical == null || slice == null)
				throw new InternalError('missing canonical module "$name" during snapshot splice');
			typeAliases = prevSnap.typeAliases;
			enums = prevSnap.enums;
			abstracts = prevSnap.abstracts;
			dimensions = prevSnap.dimensions;
			interfaces = prevSnap.interfaces;
			classes = prevSnap.classes;
			interfaceModules = prevSnap.interfaceModules;
			enumModules = prevSnap.enumModules;
			derived = prevSnap.derived;
			derivedClasses = prevSnap.derivedClasses;
			derivedMethodsByClass = prevSnap.derivedMethodsByClass;
			derivedMethodsByEnum = prevSnap.derivedMethodsByEnum;
			derivedByModule = prevSnap.derivedByModule;
			defaultCopies = prevSnap.defaultCopies;
			defaultUnits = prevSnap.defaultUnits;
			keptClasses = prevSnap.keptClasses;
			implicitInitConstructors = prevSnap.implicitInitConstructors;

			if (slice.abstractCount > 0) {
				abstracts = prevSnap.abstracts.copy();
				for (j in 0...slice.abstractCount)
					abstracts[slice.abstractStart + j] = canonical.abstracts[j];
			}
			if (slice.dimensionCount > 0) {
				dimensions = prevSnap.dimensions.copy();
				for (j in 0...slice.dimensionCount)
					dimensions[slice.dimensionStart + j] = canonical.dimensions[j];
			}
			if (slice.classCount > 0) {
				classes = prevSnap.classes.copy();
				for (j in 0...slice.classCount) {
					classes[slice.classStart + j] = canonical.classes[j];
					changedClasses.push(slice.classStart + j);
				}
			}

			var deltaFn = canonical.functions.length - slice.fnCount,
				deltaProgFn = canonical.programFunctions.length - slice.programFnCount;
			if (deltaFn == 0) {
				functions = prevSnap.functions.copy();
				for (j in 0...slice.fnCount)
					functions[slice.fnStart + j] = canonical.functions[j];
			} else {
				var prevFns = prevSnap.functions;
				functions = [];
				functions.reserve(prevFns.length + deltaFn);
				for (k in 0...slice.fnStart)
					functions.push(prevFns[k]);
				for (fn in canonical.functions)
					functions.push(fn);
				for (k in (slice.fnStart + slice.fnCount)...prevFns.length)
					functions.push(prevFns[k]);
			}
			derivedStart = prevSnap.derivedStart + deltaFn;

			if (deltaProgFn == 0) {
				if (slice.programFnCount > 0) {
					programFunctions = prevSnap.programFunctions.copy();
					for (j in 0...slice.programFnCount) {
						programFunctions[slice.programFnStart + j] = canonical.programFunctions[j];
						changedFunctions.push(slice.programFnStart + j);
					}
				} else
					programFunctions = prevSnap.programFunctions;
			} else {
				var prevProgFns = prevSnap.programFunctions;
				programFunctions = [];
				programFunctions.reserve(prevProgFns.length + deltaProgFn);
				for (k in 0...slice.programFnStart)
					programFunctions.push(prevProgFns[k]);
				for (fn in canonical.programFunctions)
					programFunctions.push(fn);
				for (k in (slice.programFnStart + slice.programFnCount)...prevProgFns.length)
					programFunctions.push(prevProgFns[k]);
			}

			if (deltaFn == 0 && deltaProgFn == 0) {
				moduleSlices = prevSnap.moduleSlices;
			} else {
				moduleSlices = prevSnap.moduleSlices.copy();
				moduleSlices.set(nameSym, {
					aliasStart: slice.aliasStart,
					aliasCount: slice.aliasCount,
					enumStart: slice.enumStart,
					enumCount: slice.enumCount,
					abstractStart: slice.abstractStart,
					abstractCount: slice.abstractCount,
					dimensionStart: slice.dimensionStart,
					dimensionCount: slice.dimensionCount,
					interfaceStart: slice.interfaceStart,
					interfaceCount: slice.interfaceCount,
					classStart: slice.classStart,
					classCount: slice.classCount,
					fnStart: slice.fnStart,
					fnCount: canonical.functions.length,
					programFnStart: slice.programFnStart,
					programFnCount: canonical.programFunctions.length
				});
				for (k in (idx + 1)...names.length) {
					var nextSym = SymbolTable.known(names[k]);
					var nextSlice = nextSym.isNone() ? null : moduleSlices.get(nextSym);
					if (nextSlice != null)
						moduleSlices.set(nextSym, {
							aliasStart: nextSlice.aliasStart,
							aliasCount: nextSlice.aliasCount,
							enumStart: nextSlice.enumStart,
							enumCount: nextSlice.enumCount,
							abstractStart: nextSlice.abstractStart,
							abstractCount: nextSlice.abstractCount,
							dimensionStart: nextSlice.dimensionStart,
							dimensionCount: nextSlice.dimensionCount,
							interfaceStart: nextSlice.interfaceStart,
							interfaceCount: nextSlice.interfaceCount,
							classStart: nextSlice.classStart,
							classCount: nextSlice.classCount,
							fnStart: nextSlice.fnStart + deltaFn,
							fnCount: nextSlice.fnCount,
							programFnStart: nextSlice.programFnStart + deltaProgFn,
							programFnCount: nextSlice.programFnCount
						});
				}
			}

			owners = prevSnap.owners.copy();
			for (j in 0...slice.fnCount) {
				var oldName = prevSnap.functions[slice.fnStart + j].name;
				if (owners.get(oldName) == name)
					owners.remove(oldName);
			}
			var prevGen = prevSnap.canonicalGeneratedByModule.get(nameSym);
			if (prevGen != null)
				for (genName in prevGen)
					if (owners.get(genName) == name)
						owners.remove(genName);
			for (cls in canonical.classes)
				owners.set(cls.name + ".new", name);
			for (fn in canonical.functions)
				owners.set(fn.name, name);
			for (genName in canonical.generated)
				owners.set(genName, name);

			canonicalGeneratedByModule = prevSnap.canonicalGeneratedByModule.copy();
			canonicalGeneratedMap = prevSnap.canonicalGeneratedMap.copy();
			if (canonical.generated.length > 0) {
				canonicalGeneratedByModule.set(nameSym, canonical.generated.copy());
				canonicalGeneratedMap.set(name, [for (genName in canonical.generated) genName => true]);
			} else {
				canonicalGeneratedByModule.remove(nameSym);
				canonicalGeneratedMap.remove(name);
			}
			generatedByModule = canonicalGeneratedMap.copy();

			var nowMs = Clock.unixTime() * 1000.0;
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

			canonicalizedAt = Clock.unixTime() * 1000.0;
			for (module => lambdaNames in generatedByModule) {
				var list:Array<String> = [];
				for (lambdaName in lambdaNames.keys()) {
					owners.set(lambdaName, module);
					list.push(lambdaName);
				}
				canonicalGeneratedByModule.set(SymbolTable.intern(module), list);
				canonicalGeneratedMap.set(module, lambdaNames.copy());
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
				if (!tracksIncremental)
					continue;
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
				if (!tracksIncremental)
					continue;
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
				if (!tracksIncremental)
					continue;
				var dependencies = [facts.id(FactAspect.Members, copy.owner)];
				if (source != null)
					dependencies.push(facts.id(FactAspect.TypeKind, source.owner));
				facts.setDependencies(facts.id(FactAspect.Signature, qualified), dependencies);
			}
			for (copy in InterfaceDefaults.addEnums(enums, interfaces)) {
				var qualified = copy.owner + "." + copy.method.name, source = copy.method.interfaceDefault;
				if (source != null)
					defaultCopies.set(qualified, source.owner + "." + copy.method.name);
				var ownerMod = enumModules.get(copy.owner);
				functions.push(AstFunctions.withName(copy.method, qualified));
				if (ownerMod != null)
					owners.set(qualified, ownerMod);
				derived.push(qualified);
				recordDerivedEnum(copy.owner, copy.method, qualified, ownerMod);
				if (!tracksIncremental)
					continue;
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
		// A build that stays lazy brought them up to date already (`ProgramPurity.updateRestored`).
		var purity = context.state.purity,
			keepPurityNodes = context.session != null;
		if (!stayLazy) {
			purity.update(session.canonicalOf, names, derivedClasses, derived, owners, keepPurityNodes, strictBodies);
			if (context.options.checkReuse)
				checkPurity(purity, keepPurityNodes, classes, interfaces, enums, abstracts, typeAliases,
					programFunctions);
		}

		// The modules a class of which read, when its declaration was last typed, a fact that changed since; whether the units
		// were checked at all, without which nothing says which declarations still hold.
		var invalidDeclarations = readerDeclarations, declarationsChecked = false;
		var invalid:Map<String, Bool> = [],
			recordInvalidations = context.session != null || context.options.checkReuse
				|| HostEnv.variable("HAXEON_EXPLAIN_INVALIDATION") != null,
			invalidationReasons:Null<SymbolMap<Array<InvalidationReason>>> = recordInvalidations
				? new SymbolMap() : null,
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
			var candidates = unitsToCheck(facts, lastUnitCheck, names);
			var changedUnits:Array<Int> = [], changes:Array<Int> = [];
			declarationsChecked = true;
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
				// A class's declaration is no body: it is typed again with its module's declarations (`invalidDeclarations`).
				var declared = UnitKind.declaredClass(unit);
				if (declared != null) {
					if (facts.firstChanged(record, null) >= 0) {
						changedUnits.push(id);
						invalidDeclarations.set(record.module, true);
					}
					return;
				}
				// A function, or a field's initializer, kept while only the implementations of specializations it goes through changed.
				var caller = state.revision == state.lastGoodRevision
					&& !state.packageCode
					&& (owners.exists(unit) ? state.units.hasTyped(unit) : UnitKind.initializedClass(unit) != null
					&& UnitKind.exists(unit, owners, state));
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
				} else if (!UnitKind.exists(unit, owners, state) && !defaultUnits.exists(unit)) {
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
		var changedExtensionModules:Null<SymbolMap<Bool>> = null;
		if (context.session != null || !initialBuild || recordInvalidations) {
			if ((canReuseSnap || canSpliceSnap) && prevSnap != null && prevSnap.staticExtensions == staticExtensions) {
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
							changedExtensionModules = new SymbolMap();
						changedExtensionModules.set(SymbolTable.intern(moduleName), true);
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
							changedExtensionModules = new SymbolMap();
						changedExtensionModules.set(SymbolTable.intern(moduleName), true);
					}
				}
			}
		}
		if (changedExtensionModules != null)
			for (fn in functions) {
				var owner = owners.get(fn.name);
				if (owner != null && changedExtensionModules.exists(SymbolTable.known(owner)))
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
					var canonical = session.canonicalOf(owner);
					if (canonical != null)
						for (fn in canonical.functions)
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
			dimensions: dimensions,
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
		var settledWarm = (canReuseSnap || canSpliceSnap) && prevSnap != null && !initialBuild && !hasPendingIr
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
		// What gave each edge first in the last walk that reached what a whole walk does (`DemandedBodies.keepsFirsts`); without one,
		// this walk notes it, which it keeps when it reaches that too, as the first of a session does.
		var demandScope = context.session,
			givers = demandScope == null ? null : demandScope.demandWalkGivers;
		// Compilation units hold the library bodies the programs they were saved from reached, and no build of this one says which of
		// them it reaches: an unreached body kept for its unit would put the structures it met in the program.
		var fromUnits = !context.state.compiledOnce && context.state.storedModules.required != null;
		if (fromUnits)
			reachMayDrop = true;
		// Without a record nothing tells what the changed declarations gave.
		if (declarationsAgain.length > 0 && givers == null)
			reachMayDrop = true;
		var walk = DemandedBodies.of(canonicalProgram, functions, functions.slice(derivedStart), owners, modules,
			session.canonicalOf, programNames,
			entryPoint, context.exportedFunctions(), context.rootModules, lowers, changedKept, invalid,
			invalidModules,
			false, null, retainScanned, settledWarm, keptClasses, derivedByModule,
			demandScope != null && givers == null, givers, context.session == null ? null : facts,
			context.options.checkReuse, reachMayDrop ? null : declarationsAgain, strictBodies);
		if (walk.dropped)
			reachMayDrop = true;
		var scannedBodies = walk.scans;
		var roots = [entryPoint].concat(context.exportedFunctions()).concat(context.rootModules).join("\n");
		if (roots != session.lastBuild.demandRoots) {
			reachMayDrop = reachMayDrop || session.lastBuild.demandRoots != "";
			session.lastBuild.demandRoots = roots;
		}
		// A changed body that names less than its last scan found can have been the last to reach a library body, unless the last walk
		// that reached everything found something else name first all it no longer names.
		var namedLess = false;
		// The last segments of the names of the library bodies a restarted session kept, and of what holds them: of what an edited body
		// no longer names only these can make one leave, and the walk that finds out needs every module's syntax.
		var keptLibrary:Null<Map<String, Bool>> = null;
		function namesKeptLibrary(name:String):Bool {
			var segments = keptLibrary;
			if (segments == null) {
				segments = [];
				keptLibrary = segments;
				for (declared => module in owners) {
					var state = modules.get(module);
					if (state == null || !state.packageCode || !kept(declared))
						continue;
					var path = declared.split("."), last = path[path.length - 1];
					segments.set(last.startsWith("get_")
						? last.removePrefix("get_") : last.removePrefix("set_"),
						true);
					segments.set(last, true);
					if (path.length > 1)
						segments.set(path[path.length - 2], true);
				}
			}
			return segments.exists(QualifiedName.last(name));
		}
		if (!reachMayDrop)
			for (name => references in walk.scanned) {
				var owner = owners.get(name),
					state = owner == null ? null : modules.get(owner),
					before = state == null ? null : state.bodyReferencesOf(name),
					known = givers;
				if (before != null && before.anyLeftOutOf(references)
					&& (known != null || before.scannedAt != 0
					|| before.leftOutOf(references).filter(namesKeptLibrary).length > 0))
					namedLess = true;
				if (known != null ? !DemandedBodies.keepsFirsts(known, name, references) : namedLess) {
					reachMayDrop = true;
					break;
				}
			}
		// The record still holds when the walk reached nothing it did not: the program then reaches what the record's walk reached.
		// One that reached more knows what it added only from this walk, which does not reach all the program does, so a build whose
		// bodies also name less walks whole.
		var heldGivers = (givers != null && !reachMayDrop
			&& DemandedBodies.holdsAfter(givers, walk, invalid)) ? (walk.extendedGivers ?? givers) : null;
		// So does one that changed a declaration: the units may then be marked afresh (`ProgramUnits`), which needs all the program
		// reaches to tell which library bodies stay.
		if ((namedLess || declarationsAgain.length > 0) && heldGivers == null)
			reachMayDrop = true;
		var made = walk.givers,
			knownReach = reachMayDrop ? null : heldGivers != null ? heldGivers.reached : made != null
				? made.reached : null;
		var unitsReach:Null<compiler.compilation.ProgramUnits.RestoredReach> = null,
			wholeReach:Null<Map<String, Bool>> = null,
			checkedReach:Null<Map<String, Bool>> = null;
		if (!reachMayDrop && context.options.checkReuse) {
			checkedReach = DemandedBodies.of(canonicalProgram, functions, functions.slice(derivedStart), owners,
				modules, session.canonicalOf,
				programNames, entryPoint, context.exportedFunctions(), context.rootModules, lowers, changedKept,
				invalid,
				invalidModules, true,
				walk.scanned.copy(), true, false, null, null, false, null, context.session == null ? null : facts,
				true).reached;
			// Walked whole again, the program reaches what the record says it does.
			if (knownReach != null) {
				var held = knownReach;
				for (name in held.keys())
					if (!checkedReach.exists(name))
						throw new InternalError('--check-reuse: the demand walk was kept, yet walking it whole no longer reaches $name');
				for (name in checkedReach.keys())
					if (!held.exists(name))
						throw new InternalError('--check-reuse: the demand walk was kept, yet walking it whole reaches $name too');
			}
		}
		function rebuildEagerProgram():AstProgram {
			materializeAllEager();
			stayLazy = false;
			collectContributions();
			canonicalGeneratedByModule = new SymbolMap();
			canonicalGeneratedMap = [];
			for (module => lambdaNames in generatedByModule) {
				var list:Array<String> = [];
				for (lambdaName in lambdaNames.keys()) {
					owners.set(lambdaName, module);
					list.push(lambdaName);
				}
				canonicalGeneratedByModule.set(SymbolTable.intern(module), list);
				canonicalGeneratedMap.set(module, lambdaNames.copy());
			}
			derived = [];
			derivedClasses = [];
			derivedMethodsByClass = new SymbolMap();
			derivedMethodsByEnum = new SymbolMap();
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
			for (copy in InterfaceDefaults.addEnums(enums, interfaces)) {
				var qualified = copy.owner + "." + copy.method.name, source = copy.method.interfaceDefault;
				if (source != null)
					defaultCopies.set(qualified, source.owner + "." + copy.method.name);
				var ownerMod = enumModules.get(copy.owner);
				functions.push(AstFunctions.withName(copy.method, qualified));
				if (ownerMod != null)
					owners.set(qualified, ownerMod);
				derived.push(qualified);
				recordDerivedEnum(copy.owner, copy.method, qualified, ownerMod);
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
			context.state.purity.update(session.canonicalOf, names, derivedClasses, derived, owners,
				keepPurityNodes, strictBodies);
			canonicalProgram = {
				packageName: null,
				imports: [],
				aliases: typeAliases,
				enums: enums,
				abstracts: abstracts,
				dimensions: dimensions,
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
				session.canonicalOf, programNames,
				entryPoint, context.exportedFunctions(), context.rootModules, lowers, changedKept, invalid,
				invalidModules,
				true,
				walk.scanned, true, false, null, null, demandScope != null, null,
				context.session == null ? null : facts,
				context.options.checkReuse, null, strictBodies);
			scannedBodies += walk.scans;
			if (fromUnits)
				unitsReach = new compiler.compilation.ProgramUnits.RestoredReach(context.state, owners, classes,
					invalid,
					walk.reached);
			wholeReach = unitsReach == null ? walk.reached : unitsReach.reached;
			if (demandScope != null)
				demandScope.demandWalkGivers = walk.givers;
		} else if (demandScope != null) {
			if (heldGivers != null && heldGivers != givers)
				demandScope.demandWalkGivers = heldGivers;
			else if (heldGivers == null && (givers != null || walk.givers != null))
				demandScope.demandWalkGivers = walk.givers;
		}
		// The next walk follows what this one scanned; a compile that keeps no session has no next walk. A scan the walk took
		// from the module is the module's already, and leaves it the module the last build ended with.
		var scope = context.session;
		if (scope != null)
			for (name => references in walk.scanned) {
				var owner = owners.get(name), state = owner == null ? null : modules.get(owner);
				if (references.scannedAt == StoredReferences.PLACEHOLDER) {
					// The body changed where this walk could not read it, and later builds take its module as settled: its last
					// scan is of another text, and the next walk, finding none, reads it and follows all the program reaches.
					var held = state == null ? null : state.bodyReferencesOf(name),
						body = held == null ? -1 : facts.existing(FactAspect.Body, name);
					if (owner != null && held != null && body >= 0 && facts.changedRevision(body) > held.scannedAt) {
						var writable = context.state.writableState(owner, rollbackModules);
						scope.moduleRecord(writable).bodyReferences.remove(name);
						session.lastBuild.demandRoots = UNREAD_BODIES;
					}
				} else if (owner != null && state != null && state.bodyReferencesOf(name) != references) {
					var writable = context.state.writableState(owner, rollbackModules);
					scope.moduleRecord(writable).bodyReferences.set(name, references);
				}
			}
		var demanded = wholeReach ?? walk.reached,
			selected:Map<String, Bool> = [];
		// A library body of a unit that this program does not reach, which the prune removes: typing it again would put the types it
		// meets in the program. A default's own check follows below.
		function leftByProgram(name:String):Bool {
			var owner = owners.get(name), state = owner == null ? null : modules.get(owner), reach = wholeReach;
			return fromUnits && reach != null && !reach.exists(name) && state != null && state.packageCode
				&& !defaultUnits.exists(name);
		}
		var declared:Null<SymbolMap<Bool>> = null;
		for (name in invalid.keys())
			if (demanded.exists(name) || (kept(name) && !leftByProgram(name)))
				selected.set(name, true);
			else {
				if (declared == null) {
					declared = new SymbolMap<Bool>();
					for (fn in functions)
						declared.set(SymbolTable.intern(fn.name), true);
				}
				if (!declared.exists(SymbolTable.known(name)))
					selected.set(name, true);
			}
		for (name in demanded.keys())
			if (!selected.exists(name) && !typedBody(name))
				selected.set(name, true);
		// A default is checked in its interface's terms when it is new, when what it read changed (above), or when its module's
		// snapshot is refreshed; a library's when a copy of it is reached, as its bodies are typed when the program reaches them.
		var reachedDefaults = new SymbolMap<Bool>();
		for (name in selected.keys()) {
			var copied = defaultCopies.get(name);
			if (copied != null)
				reachedDefaults.set(SymbolTable.intern(copied), true);
		}
		for (unit => module in defaultUnits) {
			var state = modules.get(module);
			if (state == null || selected.exists(unit)
				|| (state.packageCode && !reachedDefaults.exists(SymbolTable.known(unit))))
				continue;
			if (initialBuild || !hasUnitRecord(facts, unit, module)
				|| (refreshUnchangedModules && invalidModules.exists(module)))
				selected.set(unit, true);
		}
		var materializeNameFn:Null<(SemanticProgram, String) -> Void> = null;
		var materializeAllFn:Null<(SemanticProgram) -> Void> = null;
		if (stayLazy) {
			// Only after invalidation, purity and body selection have settled. Exclude the owners of
			// selected bodies and invalid declarations so lazy materialization parses them in full.
			if (restoredHeaders != null) {
				for (name in invalidModules.keys())
					restoredHeaders.remove(name);
				for (name in readerDeclarations.keys())
					restoredHeaders.remove(name);
				for (unit in selected.keys()) {
					var owner = owners.get(unit);
					if (owner != null)
						restoredHeaders.remove(owner);
				}
				context.restoredHeaders = restoredHeaders;
			}
			function resolveLazyModule(target:String):Null<String> {
				var mod = owners.get(target);
				if (mod != null && lazySet.exists(SymbolTable.known(mod)))
					return mod;
				return programNames.moduleDeclaring(target, module -> lazySet.exists(SymbolTable.known(module)));
			}
			function materializeLazyModule(semantic:SemanticProgram, moduleName:String):Void {
				var modSym = SymbolTable.known(moduleName);
				if (!lazySet.exists(modSym))
					return;
				lazySet.remove(modSym);
				var state = modules.get(moduleName);
				if (state == null)
					return;
				var built = session.queries.untracked(() -> session.canonicalModules.get(session.queries,
					session.inputs.moduleId(moduleName)));
				state = modules.get(moduleName);
				if (state == null)
					return;
				commitCanonicalModule(moduleName, state, built, null, true);
				for (iface in built.interfaces)
					interfaceModules.set(iface.name, moduleName);
				for (en in built.enums)
					enumModules.set(en.name, moduleName);
				for (fn in built.functions)
					owners.set(fn.name, moduleName);
				for (cls in built.classes)
					owners.set(cls.name + ".new", moduleName);
				if (built.generated.length > 0) {
					generatedByModule.set(moduleName, [for (lambdaName in built.generated) lambdaName => true]);
					for (lambdaName in built.generated)
						owners.set(lambdaName, moduleName);
				}
				// Materialize bases/interfaces of any class or enum in this module that needs derived methods.
				var modClasses = built.classes.copy();
				var modEnums = built.enums.copy();
				var needsDerived = false;
				var extraClasses:Array<AstClass> = [],
					extraInterfaces:Array<compiler.syntax.Ast.AstInterface> = [];
				var seenExtraClasses = new SymbolMap<Bool>();
				for (c in modClasses)
					seenExtraClasses.set(SymbolTable.intern(c.name), true);
				var seenExtraInterfaces = new SymbolMap<Bool>();
				for (i in built.interfaces)
					seenExtraInterfaces.set(SymbolTable.intern(i.name), true);
				function ensureBaseChain(type:Null<AstType>):Void
					switch type {
						case NamedType(baseName) | AppliedType(baseName, _):
							var baseSym = SymbolTable.intern(baseName);
							if (seenExtraClasses.exists(baseSym))
								return;
							var baseMod = resolveLazyModule(baseName);
							if (baseMod != null)
								materializeLazyModule(semantic, baseMod);
							var baseDecl = semantic.declarations.classes.entry(baseName);
							if (baseDecl != null) {
								seenExtraClasses.set(baseSym, true);
								extraClasses.push(baseDecl);
								ensureBaseChain(baseDecl.base);
							}
						default:
					}
				function ensureIfaceChain(type:Null<AstType>):Void
					switch type {
						case NamedType(ifaceName) | AppliedType(ifaceName, _):
							var ifaceSym = SymbolTable.intern(ifaceName);
							if (seenExtraInterfaces.exists(ifaceSym))
								return;
							var ifaceMod = resolveLazyModule(ifaceName);
							if (ifaceMod != null)
								materializeLazyModule(semantic, ifaceMod);
							var ifaceDecl = semantic.declarations.interfaces.entry(ifaceName);
							if (ifaceDecl != null) {
								seenExtraInterfaces.set(ifaceSym, true);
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
				for (en in modEnums)
					if (en.conformances != null && en.conformances.length > 0) {
						needsDerived = true;
						for (iface in en.conformances)
							ensureIfaceChain(iface);
					}
				if (needsDerived) {
					var combinedClasses = modClasses.concat(extraClasses);
					var combinedInterfaces = built.interfaces.concat(extraInterfaces);
					var ownNames = new SymbolMap<Bool>();
					for (c in modClasses)
						ownNames.set(SymbolTable.intern(c.name), true);
					for (constructor in ImplicitConstructors.add(combinedClasses))
						if (ownNames.exists(SymbolTable.known(constructor.owner))) {
							var qualified = constructor.owner + ".new";
							owners.set(qualified, moduleName);
							derived.push(qualified);
						}
					for (accessor in InterfaceFieldAccessors.add(combinedClasses, combinedInterfaces))
						if (ownNames.exists(SymbolTable.known(accessor.owner))) {
							var qualified = accessor.owner + "." + accessor.method.name;
							owners.set(qualified, moduleName);
							derived.push(qualified);
						}
					for (copy in InterfaceDefaults.add(combinedClasses, combinedInterfaces))
						if (ownNames.exists(SymbolTable.known(copy.owner))) {
							var qualified = copy.owner + "." + copy.method.name,
								source = copy.method.interfaceDefault;
							if (source != null)
								defaultCopies.set(qualified, source.owner + "." + copy.method.name);
							owners.set(qualified, moduleName);
							derived.push(qualified);
						}
					for (copy in InterfaceDefaults.addEnums(modEnums, combinedInterfaces)) {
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
					enums: modEnums,
					abstracts: built.abstracts,
					dimensions: built.dimensions,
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
				var remaining = [for (mod in lazySet.keys()) mod.name()];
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
					unitScopes: unitScopes,
					moduleSlices: moduleSlices,
					functions: functions,
					programFunctions: programFunctions,
					typeAliases: typeAliases,
					enums: enums,
					abstracts: abstracts,
					dimensions: dimensions,
					interfaces: interfaces,
					classes: classes,
					owners: canReuseSnap && prevSnap != null ? prevSnap.owners : owners.copy(),
					interfaceModules: interfaceModules,
					enumModules: enumModules,
					canonicalGeneratedByModule: canonicalGeneratedByModule,
					canonicalGeneratedMap: canonicalGeneratedMap,
					derived: derived,
					derivedClasses: derivedClasses,
					derivedMethodsByClass: derivedMethodsByClass,
					derivedMethodsByEnum: derivedMethodsByEnum,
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
		var invalidatedAt = Clock.unixTime() * 1000.0;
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
			canonicalDelta: (canReuseSnap || canSpliceSnap) && prevSnap != null
				&& classes.length == prevSnap.classes.length
				&& programFunctions.length == prevSnap.programFunctions.length ? {
					baseClasses: prevSnap.classes,
					classes: classes,
					changedClasses: changedClasses,
					baseFunctions: prevSnap.programFunctions,
					functions: programFunctions,
					changedFunctions: changedFunctions
				} : null,
			functions: functions,
			derived: derived,
			owners: owners,
			staticExtensions: staticExtensions,
			unitScopes: unitScopes,
			generatedByModule: generatedByModule,
			defaultCopies: defaultCopies,
			defaultUnits: defaultUnits,
			interfaceModules: interfaceModules,
			staleModules: invalidModules,
			invalidated: invalidated,
			invalidDeclarations: declarationsChecked ? invalidDeclarations : null,
			restoredDeclarationsValid: canReuseRestoredDeclarations
				&& (stayLazy || facts.declarationsChangedAt < facts.buildRevision)
				&& !reachMayDrop && declarationsAgain.length == 0,
			lazyRestart: stayLazy,
			materializeName: materializeNameFn,
			materializeAll: materializeAllFn,
			materializeProgram: materializeProgramFn,
			selected: selected,
			wholeReach: wholeReach,
			unitsReach: unitsReach,
			knownReach: knownReach,
			namedLess: namedLess && wholeReach == null,
			declarationsFollowedAgain: wholeReach == null ? declarationsAgain : [],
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
			allocatedBytes: HostGc.allocatedBytes() - allocatedAtStart,
			scannedBodies: scannedBodies
		};
		return result;
	}

	/** Canonicalizes one module on demand for incremental editor paths, reusing `programNames` and `nameIndex`. */
	public static function canonicalizeSingleModule(name:String, ast:AstProgram, importedTypes:Map<String, String>,
			packageTypes:Null<Array<Map<String, String>>>,
			leftOut:Array<compiler.semantic.TargetOnly.LeftOutDeclaration>, revision:Int,
			programNames:ProgramNames, nameIndex:ProgramNameIndex, aliasRevision:Int):CanonicalModule
		return canonicalizeModule({
			name: name,
			ast: ast,
			importedTypes: importedTypes,
			packageTypes: packageTypes,
			weight: 0,
			leftOut: leftOut,
			revision: revision
		}, programNames, nameIndex, aliasRevision);

	/** Canonicalizes one module into worker-local arrays; reads only immutable `programNames` and `nameIndex` tables. */
	static function canonicalizeModule(job:CanonicalModuleJob, programNames:ProgramNames,
			nameIndex:ProgramNameIndex, aliasRevision:Int,
			?sharedBuilder:compiler.syntax.AstBody.AstBodyBuilder):CanonicalModule {
		var name = job.name,
			ast = job.ast,
			moduleScope = new ModuleScope(name, ast, job.importedTypes, job.packageTypes, job.leftOut, programNames,
				nameIndex),
			aliases = moduleScope.aliases,
			locals = moduleScope.locals,
			scope = scopeKey(ast);
		var namespaceUses:Array<AliasTable.ModuleNamespaceUse> = [];
		aliases.recordNamespaceUses(namespaceUses);
		var localAliases:Array<compiler.syntax.Ast.AstTypeAlias> = [],
			localEnums:Array<compiler.syntax.Ast.AstEnum> = [],
			localAbstracts:Array<compiler.syntax.Ast.AstAbstract> = [],
			localDimensions:Array<compiler.syntax.Ast.AstDimension> = [],
			localInterfaces:Array<compiler.syntax.Ast.AstInterface> = [],
			localClasses:Array<AstClass> = [],
			localFunctions:Array<AstFunction> = [],
			localProgramFunctions:Array<AstFunction> = [],
			constructors:Array<String> = [],
			localGenerated:Map<String, Map<String, Bool>> = [];
		var ownedBuilder = sharedBuilder == null;
		var bodyBuilder = sharedBuilder != null ? sharedBuilder : new compiler.syntax.AstBody.AstBodyBuilder();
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
		var astDimensions = ast.dimensions;
		if (astDimensions != null)
			for (dimDecl in astDimensions)
				localDimensions.push(ModuleCanonicalizer.canonicalDimension(dimDecl, ast.packageName, name));
		var dimAliases:Null<Map<String, String>> = null;
		var hasAnyDimension = localDimensions.length > 0;
		if (!hasAnyDimension)
			for (abstractDecl in ast.abstracts)
				if (abstractDecl.dimension != null) {
					hasAnyDimension = true;
					break;
				}
		if (hasAnyDimension)
			dimAliases = buildDimensionAliases(name, ast, programNames);
		for (abstractDecl in ast.abstracts) {
			var canonicalAbstract = ModuleCanonicalizer.canonicalAbstract(abstractDecl, aliases, ast.packageName,
				name, locals, bodyBuilder, dimAliases);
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
				classAliases = moduleScope.ofClass(classDecl);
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
					LambdaCollector.collectExpression(initializer, UnitKind.initializer(className, field.name), name,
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
		var generatedMap = localGenerated.get(name);
		var generatedList = generatedMap == null ? [] : [for (functionName in generatedMap.keys()) functionName];
		return new CanonicalModule(scope, localAliases, localEnums, localAbstracts, localInterfaces, localClasses,
			localFunctions, localProgramFunctions, namespaceUses, constructors, generatedList, job.revision,
			aliasRevision, localDimensions);
	}

	static function buildDimensionAliases(moduleName:String, ast:AstProgram,
			programNames:ProgramNames):Map<String, String> {
		var result:Map<String, String> = [];
		// 1. All public source paths -> canonical ID (`std.units.Dimensions.Length`, `std.units.Length`, etc.).
		for (sourceName => canonicalName in programNames.sourceDimensionAliases) {
			result.set(sourceName, canonicalName);
			result.set(canonicalName, canonicalName);
		}
		// 2. Root-package, enclosing-package, and same-package public dimensions by short name.
		var pkgList:Array<String> = [""];
		var pkg = ast.packageName;
		if (pkg != null && !pkg.isEmpty()) {
			var parts = pkg.split("."), acc = "";
			for (part in parts) {
				acc = acc.isEmpty() ? part : acc + "." + part;
				pkgList.push(acc);
			}
		}
		for (prefix in pkgList) {
			for (canonicalName in programNames.sourceDimensionAliases) {
				var dimPkg = QualifiedName.parentOrEmpty(canonicalName),
					shortName = QualifiedName.last(canonicalName);
				if (dimPkg == prefix)
					result.set(shortName, canonicalName);
			}
		}
		// 3. Explicit, module, and wildcard imports (`import pkg.*;`, `import pkg.Dims.*;`, `import pkg.Dims.Length;`, `as Alias`).
		for (imported in ast.imports) {
			var path = imported.path;
			if (ModuleAnalyzer.isWildcardImport(path)) {
				var prefix = ModuleAnalyzer.importModulePath(path);
				var modDims = programNames.dimensionsByModule.get(prefix);
				if (modDims != null)
					for (entry in modDims)
						result.set(compiler.core.QualifiedName.last(entry.declarationName), entry.declarationName);
				for (canonicalName in programNames.sourceDimensionAliases) {
					var dimPkg = QualifiedName.parentOrEmpty(canonicalName);
					if (dimPkg == prefix)
						result.set(compiler.core.QualifiedName.last(canonicalName), canonicalName);
				}
			} else {
				var direct = programNames.sourceDimensionAliases.get(path);
				if (direct != null) {
					var shortName = imported.alias != null ? imported.alias : compiler.core.QualifiedName.last(path);
					result.set(shortName, direct);
				}
				var modDims = programNames.dimensionsByModule.get(path);
				if (modDims != null) {
					var modShort = imported.alias != null ? imported.alias : compiler.core.QualifiedName.last(path);
					for (entry in modDims) {
						var shortName = compiler.core.QualifiedName.last(entry.declarationName);
						result.set(shortName, entry.declarationName);
						result.set(modShort + "." + shortName, entry.declarationName);
					}
				}
			}
		}
		// 4. Module's own base dimensions (highest precedence, including private ones).
		var ownDims = ast.dimensions;
		if (ownDims != null)
			for (decl in ownDims) {
				var canonical = ModuleCanonicalizer.typePath(moduleName, ast.packageName, decl.name, decl.visibility);
				result.set(decl.name, canonical);
				result.set(canonical, canonical);
				if (ast.packageName != null && !ast.packageName.isEmpty())
					result.set(ModuleCanonicalizer.qualifiedTypeName(ast.packageName, decl.name), canonical);
			}
		return result;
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
	static function checkPurity(purity:ProgramPurity, keepNodes:Bool,
			classes:Array<AstClass>,
			interfaces:Array<compiler.syntax.Ast.AstInterface>, enums:Array<compiler.syntax.Ast.AstEnum>,
			abstracts:Array<compiler.syntax.Ast.AstAbstract>, aliases:Array<compiler.syntax.Ast.AstTypeAlias>,
			programFunctions:Array<AstFunction>):Void {
		var signatures:Map<String, AstFunction> = [];
		SemanticProgram.fillSignatures(interfaces, classes, abstracts, programFunctions, signatures, null);
		purity.check(signatures, [for (decl in classes) decl.name => decl],
			[for (decl in interfaces) decl.name => decl],
			[for (decl in enums) decl.name => decl], [for (decl in abstracts) decl.name => decl],
			[for (decl in aliases) decl.name => decl], keepNodes);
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
				throw new compiler.core.InternalError('--check-reuse: unit ${facts.name(id)} read ${facts.name(changed)} '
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
			previous:Null<ProgramNames>, current:ProgramNames):Null<SymbolMap<Bool>> {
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
		var now = new SymbolMap<Bool>(),
			before = new SymbolMap<Bool>();
		for (name in current.moduleOrder)
			now.set(SymbolTable.intern(name), true);
		for (name in previousOrder) {
			var nameSym = SymbolTable.intern(name);
			before.set(nameSym, true);
			if (now.exists(nameSym))
				continue;
			var prints = facts.prints.of(name);
			if (!session.modules.exists(name))
				leaveFacts(name);
			else if (prints != null) {
				DeclarationPrints.moveMembership(facts, prints, -1);
				facts.prints.park(name, facts.buildRevision);
			}
		}
		var arrived = new SymbolMap<Bool>();
		for (name in current.moduleOrder) {
			var nameSym = SymbolTable.intern(name);
			if (before.exists(nameSym))
				continue;
			var leftAt = facts.prints.returned(name), prints = facts.prints.of(name);
			if (leftAt != null && prints != null)
				DeclarationPrints.moveMembership(facts, prints, leftAt);
			arrived.set(nameSym, leftAt == null || prints == null);
		}
		return arrived.isEmpty() ? null : arrived;
	}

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

	/**
	 * The units that can have read a fact changed since they were typed, in fact order, or null when that may be any of them: those
	 * reading what changed since `last`, the last check, and those it left changed, when it checked every module of `names`.
	 */
	static function unitsToCheck(facts:DeclarationFacts, last:Null<UnitCheck>, names:Array<String>):Null<Array<Int>> {
		if (last == null)
			return null;
		for (name in names)
			if (!last.modules.exists(name))
				return null;
		var candidates = facts.unitsReading(last.at);
		if (candidates == null || last.pending.length == 0)
			return candidates;
		// A unit found changed and not typed again since (an initializer whose field is gone) is changed still.
		var listed:Map<Int, Bool> = [for (id in candidates) id => true];
		for (id in last.pending)
			if (!listed.exists(id))
				candidates.push(id);
		candidates.sort((left, right) -> left - right);
		return candidates;
	}

	/**
	 * The modules of `modules` a unit of which, one of `candidates` (all when null), read a fact that changed since it was typed, and
	 * those of them where that unit is a declaration (`UnitKind.Declaration`) or a field's initializer, which a restart types with it.
	 */
	static function changedReaders(facts:DeclarationFacts, candidates:Null<Array<Int>>,
			modules:Map<String, ModuleState>):{
				modules:Map<String, Bool>,
				declarations:Map<String, Bool>
			} {
		var readers:Map<String, Bool> = [], declarations:Map<String, Bool> = [];
		for (index in 0...(candidates == null ? facts.resultLimit : candidates.length)) {
			var id = candidates == null ? index : candidates[index], record = facts.unitRecord(id);
			if (record == null || !modules.exists(record.module) || facts.firstChanged(record) < 0)
				continue;
			readers.set(record.module, true);
			var unit = facts.name(id);
			if (UnitKind.declaredClass(unit) != null || UnitKind.initializedClass(unit) != null)
				declarations.set(record.module, true);
		}
		return {modules: readers, declarations: declarations};
	}

	/**
	 * Whether the declarations that changed in the modules `edited` are functions whose change reaches only what read them, so
	 * that a restart need not load the program for it (ADR 0025 F5.3); a declaration that is no function, or a method of an
	 * interface or an abstract, was found already (`PrintsUpdate.beyondFunctions`). The program's table of accessors holds every
	 * class's, and what follows from a native or from a constructor its class did not have is made for declarations no unit
	 * reading it names. A generic class's specializations hold the methods they had, so one may only be added (`added` names the
	 * functions that are new), and only one that does not decide how the class holds its parameters (`FactAspect.GenericMembers`).
	 */
	static function onlyFunctionsChanged(facts:DeclarationFacts, edited:Array<String>, added:Map<String, Bool>,
			canonicalOf:(String) -> Null<CanonicalModule>):Bool {
		function changed(aspect:FactAspect, name:String):Bool {
			var id = facts.existing(aspect, name);
			return id >= 0 && facts.changedRevision(id) >= facts.buildRevision;
		}
		if (changed(FactAspect.Kind, DeclarationFacts.KIND_ACCESSORS))
			return false;
		for (module in edited) {
			var canonical = canonicalOf(module);
			if (canonical == null)
				return false;
			for (fn in canonical.programFunctions)
				if (fn.isExtern == true && changed(FactAspect.Signature, fn.name))
					return false;
			for (declaration in canonical.classes) {
				if (changed(FactAspect.GenericMembers, declaration.name))
					return false;
				var bound = declaration.isExtern == true
					|| compiler.types.typing.ExternTyper.bindsLibrary(declaration.metadata);
				for (method in declaration.methods) {
					var name = declaration.name + "." + method.name;
					if (changed(FactAspect.Signature, name)
						&& (bound || method.isExtern == true
						|| (added.exists(name) ? method.name == "new" : declaration.typeParameters.length > 0)))
						return false;
				}
			}
		}
		return true;
	}

	/** Whether `module`'s state holds a record of what unit `unit` read. */
	static function hasUnitRecord(facts:DeclarationFacts, unit:String, module:String):Bool {
		var record = facts.unitRecord(facts.existing(FactAspect.Unit, unit));
		return record != null && record.module == module;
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
			case Snapshot: {kind: SourceRevision, via: "text"};
			case Location: {kind: SourceRevision, via: "location"};
		};

	/** `imported` with each type an import names through another name (`ProgramNames.otherNameTargets`) named as its target. */
	public static function followOtherNames(imported:Map<String, String>,
			targets:Map<String, String>):Map<String, String> {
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
			&& (state.units.hasIr(name) || state.units.irPending(name) || state.units.irDeferred(name));

	static function hasDeclaredConstructor(cls:AstClass):Bool {
		for (method in cls.methods)
			if (method.name == "new")
				return true;
		return false;
	}

	static function sameSimpleBase(left:Null<AstType>, right:Null<AstType>):Bool {
		if (left == null && right == null)
			return true;
		if (left == null || right == null)
			return false;
		return switch [left, right] {
			case [NamedType(a), NamedType(b)]: a == b;
			default: false;
		};
	}

	static function sameSimpleTypeList(left:Array<AstType>, right:Array<AstType>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (!sameSimpleBase(left[i], right[i]))
				return false;
		return true;
	}

	static function invalidate(invalid:Map<String, Bool>, reasons:Null<SymbolMap<Array<InvalidationReason>>>,
			artifact:String, kind:InvalidationKind,
			cause:String, ?causeId:String, ?via:String):Void {
		invalid.set(artifact, true);
		if (reasons == null)
			return;
		var artifactSym = SymbolTable.intern(artifact);
		var entries = reasons.get(artifactSym);
		if (entries == null) {
			entries = [];
			reasons.set(artifactSym, entries);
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

	static function orderedInvalidations(reasons:SymbolMap<Array<InvalidationReason>>):Array<InvalidatedArtifact> {
		var result:Array<InvalidatedArtifact> = [
			for (sym => list in reasons)
				{artifact: sym.name(), reasons: list}
		];
		result.sort((left, right) -> std.Comparison.compare(left.artifact, right.artifact));
		return result;
	}

	static function hasDeferredWithoutIr(state:ModuleState):Bool {
		if (!state.units.anyDeferred())
			return false;
		for (_ => unit in state.units.all)
			if (unit.irDeferred && unit.ir == null && unit.typed != null)
				return true;
		return false;
	}
}
