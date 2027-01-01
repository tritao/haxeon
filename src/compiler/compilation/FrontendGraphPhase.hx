package compiler.compilation;

import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.core.AllocationMeter;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.QualifiedName;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.modules.SharedHelperModule;
import compiler.semantic.ModuleAnalyzer;
import compiler.semantic.ModuleCanonicalizer;
import std.time.Clock;

/**
 * Module graph resolution phase of the frontend: reachability caching, module-set invalidation,
 * outline restoration, lazy parsing, and static initialization ordering.
 */
class FrontendGraphPhase {
	/** The reachable modules and the classes in initialization order: the cached reachability when nothing it read changed. */
	static function sortedModuleNames(modules:Map<String, ModuleState>):Array<String> {
		var names = [for (name in modules.keys()) name];
		std.Comparison.sort(names);
		return names;
	}

	/**
	 * The entry, roots and indexed modules always need a full parse.
	 */
	static function allowsHeaderOnly(context:CompilationContext, entryModule:String, moduleName:String):Bool {
		var indexed = context.indexedBodyModules;
		if (indexed == null || indexed.exists(moduleName) || moduleName == entryModule)
			return false;
		return context.rootModules.indexOf(moduleName) < 0;
	}

	static function needsFullUpgrade(state:ModuleState, headerOnly:Bool):Bool
		return state.ast != null && state.headerOnly && !headerOnly;

	/**
	 * Whether a module already parsed header-only on a previous restored build can keep its header-only syntax tree in this
	 * build rather than eagerly upgrading to full syntax during graph resolution.
	 */
	static function keepsRestoredHeader(context:CompilationContext, state:ModuleState):Bool
		return state.headerOnly && context.allowRestoredHeaders && !context.options.checkReuse
			&& !context.tolerateUnresolved && state.lastGoodRevision == state.revision
			&& (context.fullBodyModules == null || !context.fullBodyModules.exists(state.name));

	public static function resolveGraph(build:FrontendBuild):Void {
		var context = build.context,
			entryModule = build.entryModule,
			token = build.token,
			modules = context.state.modules,
			graph = context.graph;
		// Placeholders go when this pass does not tolerate unresolved names (so strict checks like `validate` never see them)
		// or before names are resolved again for a changed set of modules, so none shadows a module that is now there;
		// reachability makes them again for what is still missing.
		if (!context.tolerateUnresolved || context.state.moduleSetChanges.length > 0)
			for (placeholder in ModuleReachability.removePlaceholders(modules))
				releasePlaceholder(context, placeholder);
		var addedNames:Null<Map<String, Bool>> = null,
			addedKeys:Null<Map<Int, Bool>> = null;
		if (context.state.storedModules.hasPendingOutlines() && context.state.moduleSetChanges.length > 0) {
			addedNames = [];
			addedKeys = [];
			for (name in context.state.moduleSetChanges)
				if (!context.state.storedModules.hadStoredModule(name)) {
					addedNames.set(name, true);
					addedKeys.set(ModuleAnalyzer.resolutionReadKey(name), true);
					addedKeys.set(ModuleAnalyzer.resolutionReadKey(QualifiedName.parentOrEmpty(name) + ".*"), true);
				}
			if (Maps.isEmpty(addedNames)) {
				addedNames = null;
				addedKeys = null;
			}
		}
		resolveAgainAfterModuleSetChanges(build);
		// The graph walk parses what it reaches one module at a time; with `--parse-threads`, every module that needs it is parsed first,
		// on that many threads.
		if (!context.bodyLoading.parsesHeaders() && context.options.parseThreads > 1)
			context.moduleAnalyzer.prefetchParses([for (name in sortedModuleNames(modules)) {
				var state = modules.get(name);
				if (state != null && state.ast == null && state.outline == null
					&& !context.state.storedModules.hadStoredModule(name))
					state;
			}], context.options.parseThreads);
		// What is reachable depends on the roots as much as on the entry (an analysis can add roots of its own). Every build reaches
		// the shared helper module, whichever entry or roots it has: the helpers of types no declaration owns are its units.
		// A compile that keeps no session walks once, so has no walk to keep.
		var scope = context.session,
			queries = context.state.queries,
			inputs = context.state.inputs,
			graphRoots = context.rootModules.concat(context.runtimeModules).concat([SharedHelperModule.NAME]),
			reachabilityKey = entryModule + "\n" + graphRoots.join("\n"),
			reachabilityId = scope == null ? -1 : compiler.core.Symbol.SymbolTable.intern(reachabilityKey).toInt(),
			reachabilitySlot = scope == null ? -1 : scope.reachabilities.slotFor(reachabilityId),
			names:Array<String> = [],
			initializationClasses:Array<String> = [],
			cachedReachability = scope == null ? null : scope.reachabilities.kept(reachabilityId);
		var headerOnlyActive = context.bodyLoading.parsesHeaders();
		// Adding @:noGc can leave dependency edges unchanged. Check cached walks as well as fresh ones.
		function needsAuditUpgrade(names:Array<String>):Bool {
			var hasNoGc = false, anyHeaderOnly = false;
			for (name in names) {
				var state = modules.get(name);
				if (state == null)
					continue;
				if (state.headerOnly)
					anyHeaderOnly = true;
				if (!hasNoGc && !state.source.isStandardLibrarySource && state.source.text.contains("@:noGc"))
					hasNoGc = true;
				if (hasNoGc && anyHeaderOnly)
					return true;
			}
			return false;
		}
		var upgradedHeaderOnly = false;
		if (scope != null && cachedReachability != null) {
			for (name in cachedReachability.names) {
				var moduleId = inputs.moduleId(name),
					factSlot = scope.moduleGraphFacts.slotFor(moduleId),
					state = modules.get(name);
				if (state == null) {
					scope.moduleGraphFacts.put(queries, moduleId, SessionScope.ABSENT_GRAPH_FACTS);
					continue;
				}
				var current:ModuleState = state,
					wantHeaderOnly = (headerOnlyActive && allowsHeaderOnly(context, entryModule, name))
						|| keepsRestoredHeader(context, current);
				if (needsFullUpgrade(current, wantHeaderOnly)) {
					var writable = context.state.writableState(name, build.rollbackModules);
					writable.invalidateHeaderOnly();
					current = parseReached(build, name, false);
					upgradedHeaderOnly = true;
				} else if (current.ast == null) {
					var restored = tryRestoreOutline(build, current, addedNames, addedKeys);
					current = restored != null ? restored : parseReached(build, name, wantHeaderOnly);
				}
				var keptFact = scope.moduleGraphFacts.kept(moduleId);
				if (keptFact != null && keptFact.present && keptFact.dependencies == current.dependencies) {
					scope.moduleGraphFacts.hold(queries, factSlot);
					continue;
				}
				var nextFact:SessionScope.ModuleGraphFacts = {
					present: true,
					dependencies: current.dependencies,
					classes: classesOf(modules, name)
				};
				var storedFact = scope.moduleGraphFacts.put(queries, moduleId, nextFact);
				if (storedFact != nextFact)
					scope.moduleGraphFacts.replace(factSlot, nextFact);
			}
		}
		if (!upgradedHeaderOnly && scope != null && cachedReachability != null
			&& scope.reachabilities.current(queries, reachabilitySlot)
			&& !(headerOnlyActive && needsAuditUpgrade(cachedReachability.names))) {
			names = cachedReachability.names.copy();
			initializationClasses = cachedReachability.initializationClasses.copy();
			if (context.tolerateUnresolved)
				context.moduleAnalyzer.suggestImports(ModuleReachability.reportMissing(modules, names,
					name -> context.state.writableState(name, build.rollbackModules)));
		} else {
			var parseThreads = context.options.parseThreads > 1
				? context.options.parseThreads : compiler.ir.pipeline.IrFunctionStages.irThreads();
			function walkGraph(useHeaderOnly:Bool):Array<String> {
				if (entryModule != ModuleReachability.NO_ENTRY && !modules.exists(entryModule))
					context.moduleAnalyzer.loadSourceModuleDependency(entryModule);
				for (root in graphRoots)
					if (!modules.exists(root))
						context.moduleAnalyzer.loadSourceModuleDependency(root);
				var reachability = new ModuleReachability(modules, entryModule, graphRoots,
					context.tolerateUnresolved);
				// An editor's first analysis of a file parses its whole closure, which a chain of dependencies would do one by one.
				// Under header-only demand loading, skip full-body prediction so closed body-only chains are not prefetched.
				if (context.analysisOnly && parseThreads > 1 && !useHeaderOnly) {
					var predictStarted = now();
					var predicted = compiler.modules.ImportPrediction.unparsed(modules,
						[entryModule].concat(graphRoots), parseThreads);
					if (predicted.length >= compiler.modules.ImportPrediction.MIN_PARSES)
						context.moduleAnalyzer.prefetchParses(predicted, parseThreads);
					build.graphParseMs += now() - predictStarted;
				}
				function wantHeader(moduleName:String):Bool
					return useHeaderOnly && allowsHeaderOnly(context, entryModule, moduleName);
				while (reachability.hasNext(token)) {
					if (parseThreads > 1) {
						var wave:Array<ModuleState> = [reachability.next()];
						while (reachability.hasNext(token))
							wave.push(reachability.next());
						var unparsed:Array<ModuleState> = [];
						for (state in wave) {
							var header = wantHeader(state.name) || keepsRestoredHeader(context, state);
							if (needsFullUpgrade(state, header)) {
								var writable = context.state.writableState(state.name, build.rollbackModules);
								writable.invalidateHeaderOnly();
								unparsed.push(writable);
							} else if (state.ast == null
								&& tryRestoreOutline(build, state, addedNames, addedKeys) == null) {
								unparsed.push(state);
							}
						}
						// The prediction misses modules the walk itself loads, such as the standard library's, which come in small waves.
						if (unparsed.length >= 4) {
							var prefetchStarted = now();
							context.moduleAnalyzer.prefetchParses(unparsed, parseThreads,
								useHeaderOnly ? (state -> wantHeader(state.name)) : null);
							build.graphParseMs += now() - prefetchStarted;
						}
						for (reachableState in wave) {
							var latest = modules.get(reachableState.name);
							var current = latest != null ? latest : reachableState;
							var header = wantHeader(current.name) || keepsRestoredHeader(context, current);
							if (needsFullUpgrade(current, header)) {
								current = context.state.writableState(current.name, build.rollbackModules);
								current.invalidateHeaderOnly();
							}
							var parsed = current.ast == null && current.outline == null
								? parseReached(build, current.name, header) : current;
							reachability.includeDependencies(parsed);
						}
					} else {
						var reachableState = reachability.next();
						var header = wantHeader(reachableState.name) || keepsRestoredHeader(context, reachableState);
						if (needsFullUpgrade(reachableState, header)) {
							reachableState = context.state.writableState(reachableState.name, build.rollbackModules);
							reachableState.invalidateHeaderOnly();
							reachableState = parseReached(build, reachableState.name, false);
						} else if (reachableState.ast == null) {
							var restored = tryRestoreOutline(build, reachableState, addedNames, addedKeys);
							reachableState = restored != null
								? restored : parseReached(build, reachableState.name, header);
						}
						reachability.includeDependencies(reachableState);
					}
				}
				try names = reachability.finish(token,
					name -> context.state.writableState(name, build.rollbackModules)) catch (error:CompileError) {
						context.moduleAnalyzer.suggestImports(error.diagnostics);
						throw error;
					}
				// An editor's analysis went on past what is missing: its diagnostics offer imports as a failed build's would.
				if (reachability.missing.length > 0)
					context.moduleAnalyzer.suggestImports(reachability.missing);
				for (placeholder in reachability.unreached)
					releasePlaceholder(context, placeholder);
				return names;
			}
			names = walkGraph(headerOnlyActive);
			// A program with a `@:noGc` function defers no bodies (`FrontendTypingPhase.withoutDeferrable`), so upgrade
			// any header-only modules and re-walk reachability in full mode before typing.
			if (headerOnlyActive && needsAuditUpgrade(names))
				names = walkGraph(false);
			var initializationStartedAt = now();
			graph.rebuild(modules);
			var classes = [for (name in names) name => classesOf(modules, name)];
			initializationClasses = initializationOrder(names, classes);
			if (scope != null)
				scope.cacheReachability(queries, inputs, reachabilitySlot, modules, names, initializationClasses,
					classes);
			build.graphInitializationMs = now() - initializationStartedAt;
		}
		context.moduleAnalyzer.releaseLookupParses();
		build.names = names;
		build.initializationClasses = initializationClasses;
		compiler.modules.CodeIdentityTable.refresh(context, names, build.rollbackModules);
		if (!context.analysisOnly && (context.session != null || context.livePatching || context.options.checkReuse))
			for (name in names) {
				var state = modules.get(name);
				if (state != null && state.ast != null && state.outline == null)
					state.outline = compiler.modules.ModuleOutline.of(state);
			}
		build.frontendGraphDoneAt = now();
		build.allocationAfterGraph = AllocationMeter.sample();
	}

	/**
	 * Resolves again, from their kept syntax trees, the dependencies of the modules whose resolution read the name of a module that
	 * has since entered or left the program: one looked for and not found, a package listed, or a dependency found
	 * (`ModuleState.resolutionReads`). An unchanged module that names `Extra` through `import Util` depends on a module `Extra` once
	 * one appears, as a fresh build finds. Nothing is walked in a build where no module came or went.
	 */
	static function resolveAgainAfterModuleSetChanges(build:FrontendBuild):Void {
		var context = build.context, session = context.state, changes = session.moduleSetChanges;
		if (changes.length == 0)
			return;
		session.moduleSetChanges = [];
		var changed:Map<String, Bool> = [], keys:Map<Int, Bool> = [];
		for (name in changes) {
			changed.set(name, true);
			keys.set(ModuleAnalyzer.resolutionReadKey(name), true);
			keys.set(ModuleAnalyzer.resolutionReadKey(QualifiedName.parentOrEmpty(name) + ".*"),
				true);
		}
		var modules = session.modules;
		for (name in sortedModuleNames(modules)) {
			var state = modules.get(name);
			if (state == null || (state.ast == null && state.outline == null) || !readsAny(state, changed, keys))
				continue;
			var writable = session.writableState(name, build.rollbackModules);
			if (writable.ast == null) {
				writable.outline = null;
				writable.dependencies = [];
				if (context.session != null)
					context.session.moduleRecord(writable).resolutionReads = [];
			} else {
				context.moduleAnalyzer.resolveAgain(writable);
				writable.outline = compiler.modules.ModuleOutline.of(writable);
			}
		}
	}

	static function readsAny(state:ModuleState, names:Map<String, Bool>, keys:Map<Int, Bool>):Bool {
		for (key in state.resolutionReads())
			if (keys.exists(key))
				return true;
		for (name in state.dependencies)
			if (names.exists(name))
				return true;
		return false;
	}

	/** Haxe's type order: modules by path, each module's classes as it declares them (`StaticInitializationOrder`). */
	public static function initializationOrder(names:Array<String>, classes:Map<String, Array<String>>):Array<String> {
		var ordered = names.copy(), result:Array<String> = [];
		ordered.sort(compiler.ir.pipeline.StaticInitializationOrder.compareModules);
		for (name in ordered)
			for (path in classes.get(name) ?? [])
				result.push(path);
		return result;
	}

	/** The classes module `name` declares, by path, in order. */
	static function classesOf(modules:Map<String, ModuleState>, name:String):Array<String> {
		var state = modules.get(name);
		if (state == null)
			throw new InternalError('missing module "$name"');
		if (state.ast == null && state.outline != null)
			return state.outline.classes;
		var ast = state.parsedAst();
		return [
			for (classDecl in ast.classes)
				ModuleCanonicalizer.typePath(name, ast.packageName, classDecl.name, classDecl.visibility)
		];
	}

	/**
	 * Restores `state`'s dependencies and outline from `StoredModules` without parsing when its source matches, no newly added
	 * module invalidates its `resolutionReads`, and every dependency it names still exists.
	 */
	static function tryRestoreOutline(build:FrontendBuild, state:ModuleState, addedNames:Null<Map<String, Bool>>,
			addedKeys:Null<Map<Int, Bool>>):Null<ModuleState> {
		if (state.outline != null)
			return state;
		var context = build.context;
		var stored = context.state.storedModules.storedOutline(state);
		if (stored == null)
			return null;
		var outline = stored.outline;
		if (addedNames != null && addedKeys != null && outlineReadsAny(outline, addedNames, addedKeys))
			return null;
		var modules = context.state.modules;
		for (dependency in outline.dependencies)
			if (!modules.exists(dependency)) {
				context.moduleAnalyzer.loadSourceModuleDependency(dependency);
				if (!modules.exists(dependency))
					return null;
			}
		var writable = context.state.writableState(state.name, build.rollbackModules);
		writable.outline = outline;
		writable.dependencies = outline.dependencies.copy();
		// What the parse would have set, which a later configure, input refresh or warning reads of a module not parsed again.
		stored.parse.applyTo(writable);
		if (context.session != null)
			context.session.moduleRecord(writable).resolutionReads = outline.resolutionReads.copy();
		return writable;
	}

	static function outlineReadsAny(outline:compiler.modules.ModuleOutline, names:Map<String, Bool>,
			keys:Map<Int, Bool>):Bool {
		for (key in outline.resolutionReads)
			if (keys.exists(key))
				return true;
		for (name in outline.dependencies)
			if (names.exists(name))
				return true;
		return false;
	}

	/** Parses a module the graph reached without a syntax tree and records its type dependencies, timing each. */
	public static function parseReached(build:FrontendBuild, name:String, headerOnly:Bool = false):ModuleState {
		var context = build.context;
		var phaseStarted = now();
		var state = context.state.writableState(name, build.rollbackModules);
		var hasRestoredOutline = state.outline != null && !context.options.checkReuse;
		var restoredDeps = hasRestoredOutline ? state.dependencies : null;
		var restoredReads = hasRestoredOutline ? state.resolutionReads() : null;
		context.parse(state, headerOnly);
		build.graphParseMs += now() - phaseStarted;
		if (hasRestoredOutline && restoredDeps != null && restoredReads != null) {
			state.dependencies = restoredDeps;
			if (context.session != null)
				context.session.moduleRecord(state).resolutionReads = restoredReads;
		} else {
			phaseStarted = now();
			context.moduleAnalyzer.addTypeDependencies(state);
			build.graphDependencyMs += now() - phaseStarted;
			if (!context.analysisOnly
				&& (context.session != null || context.livePatching || context.options.checkReuse))
				state.outline = compiler.modules.ModuleOutline.of(state);
		}
		if (state.lastGoodRevision == state.revision && state.lastGoodAst == null)
			state.commitLastGood();
		return state;
	}

	/**
	 * Lazily parses reachable modules whose graph walk used a persisted `ModuleOutline` when `SemanticAssembly` needs their
	 * syntax trees for canonicalization, verifying restored outlines against fresh parses under `--check-reuse`.
	 */
	public static function ensureParsedForAssembly(build:FrontendBuild, unparsed:Array<ModuleState>):Void {
		if (unparsed.length == 0)
			return;
		var context = build.context;
		var parseThreads = context.options.parseThreads > 1
			? context.options.parseThreads : compiler.ir.pipeline.IrFunctionStages.irThreads();
		var headers = context.restoredHeaders;
		function header(state:ModuleState):Bool
			return headers?.exists(state.name) == true;
		if (parseThreads > 1 && unparsed.length >= 24)
			context.moduleAnalyzer.prefetchParses(unparsed, parseThreads, header);
		for (state in unparsed) {
			var restored = state.outline;
			var warnings = state.parseWarnings, suppressions = state.warningSuppressions;
			var parsed = parseReached(build, state.name, header(state));
			if (parsed.headerOnly) {
				// Body-local warnings and suppressions came from the verified full parse.
				parsed.parseWarnings = warnings;
				parsed.warningSuppressions = suppressions;
			}
			if (context.options.checkReuse && restored != null) {
				var fresh = parsed.outline;
				if (fresh == null || !restored.same(fresh))
					throw new InternalError('--check-reuse: restored ModuleOutline for ${state.name} differs from fresh parse');
			}
		}
	}

	/** Releases a placeholder module `ModuleReachability` dropped, as `Compiler.remove` releases a module. */
	static function releasePlaceholder(context:CompilationContext, placeholder:compiler.modules.ModuleState):Void {
		context.state.removedModules.set(placeholder.name, placeholder);
		context.state.declarationOwners.release(placeholder.name);
	}

	static inline function now():Float
		return Clock.unixTime() * 1000.0;
}
