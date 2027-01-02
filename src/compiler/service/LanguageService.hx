package compiler.service;

import compiler.CompilerBase;
import compiler.compilation.BackendRegistry;
import compiler.compilation.BodyLoading;
import compiler.backend.BackendTargets;
import compiler.compilation.FailedBodies.KeptFailure;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Maps;
import compiler.core.Paths;
import compiler.core.PeakProbe;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.doc.ApiModel.ApiDeclaration;
import compiler.doc.ApiModel.ApiMember;
import compiler.doc.ApiModelBuilder;
import compiler.doc.Documentation;
import compiler.doc.Documentation.DocumentationComment;
import compiler.doc.Documentation.DocumentationTools;
import compiler.doc.DocumentationCoverage;
import compiler.formatter.FormatConfig;
import compiler.modules.ModulePath;
import compiler.modules.ModuleState;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticIndex.SemanticCompletionContext;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.syntax.Ast.AstType;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Type.CompilerType;
import std.collections.ReadonlyArray;
import compiler.core.HostGc;

/** What a result says of the snapshot it was read from, which is set once the results are collected. */
typedef SnapshotTagged = {
	var ?revision:Int;
	var ?stale:Bool;
}

/** Editor-facing declaration summary, optionally marked as stale. */
typedef DocumentSymbol = {
	var ?revision:Int;
	var ?stale:Bool;
	final name:String;
	final kind:String;
	final detail:String;
	final span:SourceSpan;
}

/** Editor completion candidate derived from the effective compiler snapshot. */
typedef CompletionItem = {
	var ?revision:Int;
	var ?stale:Bool;
	final label:String;
	final kind:String;
	final detail:String;
	final ?sortText:String;
	final ?insertText:String;
	final ?identity:String;
	final ?importPath:String;
}

typedef ResolvedCompletion = {
	final detail:String;
	final documentation:String;
	final edits:Array<TextEdit>;
}

typedef SymbolDocumentation = Documentation;

typedef CompletionResult = {
	final items:Array<CompletionItem>;
	final isIncomplete:Bool;
}

/** A same-document semantic occurrence, classified for LSP highlighting. */
typedef DocumentHighlight = {
	final span:SourceSpan;
	final write:Bool;
}

/** Absolute semantic token; transport adapters own position/delta encoding. */
typedef SemanticToken = {
	final span:SourceSpan;
	final type:String;
	final modifiers:Array<String>;
}

typedef CodeLensItem = {
	final span:SourceSpan;
	final title:String;
	final command:String;
	final arguments:Array<String>;
}

typedef CodeAction = {
	final id:String;
	final title:String;
	final diagnostic:Null<Diagnostic>;
	final edits:Array<TextEdit>;

	/** Whether the action is the one fix for its diagnostic, which an editor may apply without asking: not one of several imports. */
	final preferred:Bool;
	@:optional final kind:Null<String>;
}

typedef WorkspaceSymbol = {
	final identity:String;
	final name:String;
	final kind:String;
	final ?container:String;
	final detail:String;
	final path:String;
	final span:SourceSpan;
	final revision:Int;
	final ?documentation:String;
	final deprecated:Bool;
}

typedef WorkspaceCompletionIndex = {
	final symbols:Array<WorkspaceSymbol>;
	final isIncomplete:Bool;
}

typedef InlayHint = {
	final position:Int;
	final label:String;
	final kind:String;
	final paddingLeft:Bool;
	final paddingRight:Bool;
}

typedef CallHierarchyItem = {
	final identity:String;
	final name:String;
	final kind:String;
	final detail:String;
	final path:String;
	final span:SourceSpan;
	final revision:Int;
	final ?documentation:String;
}

typedef CallHierarchyRelation = {
	final item:CallHierarchyItem;
	final ranges:Array<SourceSpan>;
}

typedef TypeHierarchyItem = {
	final identity:String;
	final name:String;
	final kind:String;
	final detail:String;
	final path:String;
	final span:SourceSpan;
	final revision:Int;
}

typedef FoldingRegion = {
	final span:SourceSpan;
	final ?kind:String;
}

typedef DocumentLink = {
	final span:SourceSpan;
	final targetPath:String;
	final tooltip:String;
}

typedef StructuralIndexEntry = {
	final revision:Int;
	final folds:Array<FoldingRegion>;
	final containers:Array<SourceSpan>;
}

typedef WorkspaceIndexEntry = {
	final revision:Int;
	final symbols:Array<WorkspaceSymbol>;
}

private typedef DocumentationIndexEntry = {
	final revision:Int;
	final comments:Array<DocumentationComment>;
}

/** Source location returned by a semantic navigation query. */
typedef SymbolLocation = {
	final ?revision:Int;
	final ?stale:Bool;
	final path:String;
	final span:SourceSpan;
}

/** Revision-aware source replacement proposed by an editor operation. */
typedef TextEdit = {
	final ?revision:Int;
	final ?stale:Bool;
	final path:String;
	final span:SourceSpan;
	final replacement:String;
}

typedef SignatureHelp = {
	final label:String;
	final parameters:Array<String>;
	final activeParameter:Int;
	var ?revision:Int;
	var ?stale:Bool;
	final ?documentation:String;
	final ?parameterDocumentation:Array<Null<String>>;
}

/** What the API model says about a declaration symbol: a type, or a member of a type or of a module. */
enum ApiEntry {
	TypeEntry(declaration:ApiDeclaration);
	/** A member, and the type that declares it (null for a module's). */
	MemberEntry(member:ApiMember, owner:Null<String>);
}

typedef SemanticQueryContext = {
	final state:ModuleState;
	final model:SemanticModel;
	final symbol:Null<SemanticSymbolId>;
	final completion:SemanticCompletionContext;
	final stale:Bool;
}

/** Cached outcome of analysing a module at a given compiler `inputRevision`. */
enum AnalysisOutcome {
	Succeeded;
	Failed(message:String);
}

/** Read-only editor queries backed by the persistent compiler state. */
@:allow(compiler.service)
class LanguageService {
	public var compiler(default, null):CompilerBase;

	final editorSources:Map<String, {text:String, physicalPath:Null<String>}> = [];
	final compilerPathByPhysical:Map<String, String> = [];
	final physicalPathByModule:Map<String, String> = [];
	final editorSourcesMutex = new std.thread.Mutex();
	final configurationCompilers:Map<String, CompilerBase> = [];
	final configurationScopes:Map<String, Null<Array<String>>> = [];
	final configurationOrder:Array<String> = [];
	var activeConfiguration:Null<String>;
	var activeIdentity:Null<String>;
	var activeDefines:Array<String> = [];
	var activeNullSafety:Array<compiler.NullSafetyRule> = [];
	var activeSourcePackages:Array<compiler.SourcePackages.SourcePackage> = [];
	var activeWarnings:Array<compiler.WarningRule> = [];
	var activeEscapingClosures:Array<String> = [];
	var activeLambdaTrailingValues = false;
	@:allow(compiler.service.LanguageServiceCompletion)
	var activeSourceScope:Null<Array<String>> = null;

	/**
	 * Whether a first analysis types the other modules' bodies later (`BodyLoading.DeferTyping`), in a session that only
	 * analyses. A server that sets it types them once it is idle (`typeDeferredBodies`); a query that reads them does so first.
	 */
	public var defersImportedBodies = false;

	/**
	 * How many project configurations keep their compiler, the active one included: going back to one of them types nothing again
	 * but what was edited since, as `update` and `remove` reach each compiler that has the file. The one used longest ago goes
	 * first, and types its whole closure again when it comes back.
	 */
	public var configurationCompilerLimit = 3;

	/**
	 * The size of the heap past which a switch of configuration also lets go of the inactive compiler used longest ago, whatever
	 * their number. One each switch: the heap holds what it let go of until the next collection.
	 */
	public var configurationHeapBudget:Int64 = 1536 * 1024 * 1024;

	/** The configurations whose compiler is kept, as `configurationKey` names them, the one used longest ago first. */
	public function warmConfigurations():ReadonlyArray<String>
		return configurationOrder;

	/** What names the compiler of a configuration: configurations with the same sources and FFI share it. */
	public static inline function configurationKey(scopeIdentity:String, ffiIdentity:String):String
		return scopeIdentity + "\n" + ffiIdentity;

	/** Lets go of the inactive compilers whose configurations fail `keep`. */
	public function pruneInactiveConfigurations(keep:(String) -> Bool):Void
		for (key in configurationOrder.copy())
			if (key != activeConfiguration && !keep(key))
				dropConfiguration(key);

	/** Lets go of the inactive compilers past `configurationCompilerLimit` and `configurationHeapBudget`. */
	function trimConfigurations():Void {
		var limit = configurationCompilerLimit < 1 ? 1 : configurationCompilerLimit;
		// The active configuration is the last.
		if (configurationOrder.length > 1 && configurationOrder.length <= limit
			&& HostGc.available && HostGc.heapBytes() > configurationHeapBudget)
			dropConfiguration(configurationOrder[0]);
		while (configurationOrder.length > limit)
			dropConfiguration(configurationOrder[0]);
	}

	/** Lets go of the compiler of the inactive configuration `key`, with its sources' text and the store it has mapped. */
	function dropConfiguration(key:String):Void {
		configurationOrder.remove(key);
		configurationScopes.remove(key);
		analysisOutcomes.remove(key);
		deferredFrom.remove(key);
		var dropped = configurationCompilers.get(key);
		configurationCompilers.remove(key);
		if (dropped != null && dropped != compiler) {
			dropped.retireSources();
			dropped.close();
		}
	}

	/** Collects modules depending on `module` across the active and cached configuration compilers. */
	public function dependentModulesAcrossConfigurations(module:String):Array<String> {
		var seen:Map<String, Bool> = [],
			result:Array<String> = [];
		function addFrom(target:CompilerBase):Void {
			for (dependent in target.dependentModules(module))
				if (!seen.exists(dependent)) {
					seen.set(dependent, true);
					result.push(dependent);
				}
		}
		addFrom(compiler);
		for (candidate in configurationCompilers)
			if (candidate != compiler)
				addFrom(candidate);
		return result;
	}

	/**
		`modules` with each one before the ones it reaches through what it depends on: analysed in that order, one analysis types
		the closure of what comes after and records their outcomes (`cachedAnalysisOutcome`), where the other order types a
		growing closure once for each of them. Modules of a cycle, and ones no analysis has read, keep no particular order.
	 **/
	public function dependentsFirst(modules:Array<String>):Array<String> {
		var wanted:Map<String, Bool> = [for (name in modules) name => true],
			visited:Map<String, Bool> = [],
			ordered:Array<String> = [],
			pending:Array<{name:String, expanded:Bool}> = [];
		for (module in modules) {
			// Depth first without recursion, as a chain of imports is as long as the workspace.
			pending.push({name: module, expanded: false});
			while (pending.length > 0) {
				var next = pending.pop() ?? break;
				if (next.expanded) {
					if (wanted.exists(next.name))
						ordered.push(next.name);
					continue;
				}
				if (visited.exists(next.name))
					continue;
				visited.set(next.name, true);
				pending.push({name: next.name, expanded: true});
				var state = compiler.modules.get(next.name);
				if (state != null)
					for (dependency in state.dependencies)
						if (!visited.exists(dependency))
							pending.push({name: dependency, expanded: false});
			}
		}
		ordered.reverse();
		return ordered;
	}

	/**
		Recorded analysis outcomes per configuration key at the compiler's `inputRevision`: any source edit, removal,
		embedded-input refresh, define or configuration change advances `inputRevision`, so stale entries miss automatically.
	 **/
	final analysisOutcomes:Map<String, {revision:Int, outcomes:Map<String, AnalysisOutcome>}> = [];

	/**
		The cached outcome of analysing `entryModule` in the active configuration at the compiler's current `inputRevision`,
		or null when it has not been analysed since inputs last changed. `roots`, those of `analyzeOpenDocuments`, also finds
		the failure of an analysis with them: a failure with other roots beside the entry can be another's, so it is kept
		apart from the entry's own.
	 **/
	public function cachedAnalysisOutcome(entryModule:String, ?roots:Array<String>):Null<AnalysisOutcome> {
		var entry = analysisOutcomes.get(configurationName());
		if (entry == null || entry.revision != compiler.state.queries.inputRevision)
			return null;
		var outcome = entry.outcomes.get(entryModule);
		return outcome != null || roots == null || roots.length == 0
			? outcome : entry.outcomes.get(outcomeKey(entryModule, roots));
	}

	/** Module names hold no space, so a key with roots is none of theirs. */
	static function outcomeKey(entryModule:String, roots:Null<Array<String>>):String
		return roots == null || roots.length == 0 ? entryModule : entryModule + " " + roots.join(" ");

	function recordAnalysisOutcome(entryModule:String, outcome:AnalysisOutcome):Void {
		var key = configurationName(),
			revision = compiler.state.queries.inputRevision,
			entry = analysisOutcomes.get(key);
		if (entry == null || entry.revision != revision) {
			entry = {revision: revision, outcomes: []};
			analysisOutcomes.set(key, entry);
		}
		entry.outcomes.set(entryModule, outcome);
	}

	/** What the per-configuration editor state is kept under: the active configuration, or the one before any is selected. */
	inline function configurationName():String
		return activeConfiguration ?? "default";

	/**
	 * The source text currently loaded in the service for `physicalPath`, or null if not loaded.
	 * Safe to call from the LSP stdin reader thread without touching disk or racing with compilation.
	 */
	public function loadedSource(physicalPath:String):Null<String> {
		var key = comparablePhysicalPath(physicalPath);
		editorSourcesMutex.acquire();
		var compilerPath = compilerPathByPhysical.get(key),
			entry = compilerPath == null ? null : editorSources.get(compilerPath),
			text = entry == null ? null : entry.text;
		editorSourcesMutex.release();
		return text;
	}

	/** Whether `path` is already loaded with the exact same `source` and `physicalPath` in both the service and active compiler. */
	public function hasUnchangedSource(path:String, source:String, ?physicalPath:String):Bool {
		editorSourcesMutex.acquire();
		var known = editorSources.get(path);
		editorSourcesMutex.release();
		if (known == null || known.text != source || !Paths.equals(known.physicalPath ?? path, physicalPath ?? path))
			return false;
		var state = compiler.modules.get(ModulePath.fromFile(path));
		return state != null && Paths.equals(state.source.path, path) && state.loadedText == source
			&& Paths.equals(state.source.physicalPath, physicalPath ?? path);
	}

	/** The physical path on disk recorded for `module`, or null if unknown. */
	public function sourcePhysicalPath(module:String):Null<String> {
		var state = compiler.modules.get(module);
		if (state != null)
			return state.source.physicalPath ?? state.source.path;
		editorSourcesMutex.acquire();
		var found = physicalPathByModule.get(module);
		editorSourcesMutex.release();
		return found;
	}

	/** The modules known across loaded editor sources and the active compiler, those with a source file (`ModuleState.isSourceFile`). */
	public function knownModules():Array<String> {
		var seen:Map<String, Bool> = [];
		editorSourcesMutex.acquire();
		for (module in physicalPathByModule.keys())
			seen.set(module, true);
		editorSourcesMutex.release();
		for (name => state in compiler.modules)
			if (state.isSourceFile())
				seen.set(name, true);
		var result = [for (name in seen.keys()) name];
		std.Comparison.sort(result);
		return result;
	}

	static inline function comparablePhysicalPath(path:String):String
		return Paths.key(path);

	final workspaceIndex:Map<String, WorkspaceIndexEntry> = [];
	var workspaceIndexOrder:Array<String> = [];
	var workspaceIndexCoverage:Map<String, Bool> = [];
	var workspaceIndexCursor = 0;
	var workspaceIndexScanActive = false;
	var workspaceIndexComplete = false;
	final documentationIndex:Map<String, DocumentationIndexEntry> = [];

	/** Describes declarations as the API reference does, for the semantic program it was made from (`apiEntry`). */
	var apiBuilder:Null<ApiModelBuilder> = null;

	var apiBuilderProgram:Null<compiler.semantic.SemanticProgram> = null;
	var apiBuilderDeclarations:Null<compiler.types.DeclarationIndex> = null;
	var apiBuilderDeclarationsRevision = -1;
	var activeNavCache:Null<LanguageServiceNavigation.NavLookupCache> = null;
	final structuralIndex:Map<String, StructuralIndexEntry> = [];
	var editorDefines:Map<String, String> = [];

	/** Whether the most recent `analyze` call completed via the body-only/no-op fast path without changing any declaration. */
	public var lastAnalysisBodyOnly(default, null):Bool = false;

	/**
	 * The standard library every configuration compiles with: the SDK's, which `haxeon lsp` and `haxeon lint` name
	 * (`project.Sdk.stdlib`), or the checkout's for its tools and tests.
	 */
	public final stdlib:String;
	final backends:BackendRegistry;

	/** Whether analyses record `TypedProgram.lambdaTrailingValues` (`CompileOptions.lambdaTrailingValues`), for the typed lint. */
	public var recordsLambdaTrailingValues = false;

	/**
		Whether the service only analyses, as the language server does: its compilers make no IR objects
		(`Compiler.analysisOnly`), so they cannot build.
	 **/
	public final analysisOnly:Bool;

	/** Optional explicit build cache override (`--build-cache=<dir>|off|on`), or null for env / project discovery. */
	public final buildCache:Null<String>;

	/** Optional explicit unit cache override (`--unit-cache=<dir>|off`), or null for env / SDK discovery. */
	public final unitCache:Null<String>;

	/** Whether the active compiler was warm-booted from a disk build cache or compilation unit cache. */
	public var storeLoaded(get, never):Bool;

	inline function get_storeLoaded():Bool
		return compiler.storeLoaded;

	var hydratingReleasedBodies = false;

	/**
	 * Whether the service reads the compiler of a build session (`overSession`), as the compile server answers an editor's
	 * queries in the session `haxeon check` keeps (ADR 0003 decision 9): the session's analyses make no semantic models, so the ones a
	 * query reads are made on demand (`compiler.semantic.EditorModels`), and the service never analyses or edits that compiler.
	 */
	public final readsSession:Bool;

	public function new(stdlib:String, ?identityState:std.bytes.Bytes, analysisOnly = false, ?buildCache:String,
			?unitCache:String, ?session:CompilerBase, ?backends:BackendRegistry) {
		this.stdlib = stdlib;
		this.backends = backends != null
			? backends : compiler.compilation.BackendRegistry.AnalysisOnlyBackendRegistry.instance;
		this.analysisOnly = analysisOnly;
		this.buildCache = buildCache;
		this.unitCache = unitCache;
		readsSession = session != null;
		compiler = session != null ? session : identityState == null
			? createCompiler(null, null, BackendTargets.defines("hl"), null)
			: makeCompiler(identityState, null, null);
		if (session != null) {
			editorDefines = session.defineValues();
			session.enableEditorModels();
		} else
			compiler.analysisOnly = analysisOnly;
	}

	/**
	 * A service that reads `session`, the compiler of a build session, as it is (`readsSession`): its queries describe what the
	 * session's last analysis typed, with semantic models made on demand from then on (`Compiler.enableEditorModels`).
	 */
	public static function overSession(session:CompilerBase, stdlib:String):LanguageService
		return new LanguageService(stdlib, null, false, null, null, session);

	/** A session's compiler is read as it is (`readsSession`): its owner analyses and edits it, never this service. */
	inline function requireOwnCompiler():Void
		if (readsSession)
			throw new compiler.core.InternalError("A language service over a build session does not change its compiler");

	function createCompiler(identityState:Null<std.bytes.Bytes>, ffi:Null<compiler.ffi.FfiRegistry.FfiConfiguration>,
			defines:Array<String>, projectCacheDirectories:Null<Array<String>>):CompilerBase {
		var stored = BuildCacheLoader.load(stdlib, defines, ffi, buildCache, unitCache, projectCacheDirectories);
		if (stored != null) {
			try {
				var warm = makeCompiler(null, ffi, stored);
				if (warm.storeLoaded) {
					if (PeakProbe.on())
						PeakProbe.mark("lsp-warm-boot-store-loaded");
					return warm;
				}
			} catch (_:compiler.query.QueryStore.StoreUnreadable) {}
		}
		return makeCompiler(identityState, ffi, null);
	}

	/** Every compiler the service makes: analysis-only here, one that builds in `BuildingLanguageService`. */
	function makeCompiler(identityState:Null<std.bytes.Bytes>, ffi:Null<compiler.ffi.FfiRegistry.FfiConfiguration>,
			stored:Null<compiler.query.QueryStore.StoredQueries>):CompilerBase
		return new CompilerBase(stdlib, backends, identityState, ffi, stored);

	/**
	 * Sets the module at compiler path `path` to `source`. `physicalPath` is the file on disk, which decides the package it
	 * belongs to (`SourcePackages`): where its `internal` declarations may be used, and whether it requires documentation.
	 */
	public function update(path:String, source:String, ?physicalPath:String):ModuleState {
		requireOwnCompiler();
		var moduleName = ModulePath.fromFile(path),
			nextKey = comparablePhysicalPath(physicalPath ?? path);
		editorSourcesMutex.acquire();
		var known = editorSources.get(path);
		if (known != null) {
			var previousKey = comparablePhysicalPath(known.physicalPath ?? path);
			if (previousKey != nextKey && compilerPathByPhysical.get(previousKey) == path)
				compilerPathByPhysical.remove(previousKey);
		}
		editorSources.set(path, {text: source, physicalPath: physicalPath});
		compilerPathByPhysical.set(nextKey, path);
		physicalPathByModule.set(moduleName, physicalPath ?? path);
		editorSourcesMutex.release();
		var previous = compiler.modules.get(moduleName),
			previousRevision = previous == null ? 0 : previous.revision,
			activeState:Null<ModuleState> = null;
		if (activeConfiguration == null) {
			activeState = compiler.update(path, source, null, physicalPath);
		} else {
			for (key => candidate in configurationCompilers) {
				if (inSourceScope(configurationScopes.get(key), physicalPath)) {
					var updated = candidate.update(path, source, null, physicalPath);
					if (candidate == compiler)
						activeState = updated;
				}
			}
		}
		if (activeState != null && activeState.revision != previousRevision)
			invalidateWorkspaceIndex();
		return activeState != null ? activeState : new ModuleState(moduleName,
			new SourceFile(path, source, false, physicalPath));
	}

	public function remove(path:String):Bool {
		requireOwnCompiler();
		var name = ModulePath.fromFile(path);
		editorSourcesMutex.acquire();
		var known = editorSources.get(path);
		editorSources.remove(path);
		if (known != null) {
			var physical = known.physicalPath ?? path,
				key = comparablePhysicalPath(physical);
			if (compilerPathByPhysical.get(key) == path)
				compilerPathByPhysical.remove(key);
			if (physicalPathByModule.get(name) == physical)
				physicalPathByModule.remove(name);
		}
		editorSourcesMutex.release();
		for (candidate in configurationCompilers)
			if (candidate != compiler)
				removeFrom(candidate, path, name);
		var removed = removeFrom(compiler, path, name);
		return removed || known != null;
	}

	/**
	 * Removes the module `name` at `path` from `target`, with what was read from it: `target`'s name resolution, and, for the
	 * active compiler, the editor's own indexes of it (a module's indexes are keyed by name and revision alone).
	 */
	function removeFrom(target:CompilerBase, path:String, name:String):Bool {
		if (!target.remove(path))
			return false;
		target.semanticWorkspace.invalidateResolutionCache();
		if (target == compiler) {
			workspaceIndex.remove(name);
			documentationIndex.remove(name);
			structuralIndex.remove(name);
			invalidateWorkspaceIndex();
		}
		return true;
	}

	/**
	 * Selects the compiler of a project configuration and gives it the configuration's defines, null-safety rules and packages, the
	 * ones the project's build passes (`project.CompilerInputs`), so the editor reports what a build reports.
	 * When `sourceScope` is given, only editor sources under those physical paths (plus virtual sources with no physical path)
	 * are loaded into this configuration's compiler.
	 */
	public function configure(identity:String, scopeIdentity:String, defines:Array<String>,
			?ffi:compiler.ffi.FfiRegistry.FfiConfiguration,
			ffiIdentity:String = "", ?nullSafety:Array<compiler.NullSafetyRule>,
			?sourcePackages:Array<compiler.SourcePackages.SourcePackage>, ?documentedPackage:String,
			?warnings:Array<compiler.WarningRule>, ?escapingClosures:Array<String>,
			?sourceScope:Array<String>, ?buildCacheDirectories:Array<String>):Void {
		requireOwnCompiler();
		var key = configurationKey(scopeIdentity, ffiIdentity),
			nextNullSafety = nullSafety == null ? [] : nullSafety,
			nextSourcePackages = sourcePackages == null ? [] : sourcePackages,
			nextWarnings = warnings == null ? [] : warnings,
			nextEscapingClosures = escapingClosures == null ? [] : escapingClosures,
			nextScope = normalizeScope(sourceScope),
			sameSettings = activeConfiguration == key
				&& activeIdentity == identity
				&& this.documentedPackage == documentedPackage
				&& activeLambdaTrailingValues == recordsLambdaTrailingValues
				&& sameStrings(activeDefines, defines)
				&& sameNullSafety(activeNullSafety, nextNullSafety)
				&& sameSourcePackages(activeSourcePackages, nextSourcePackages)
				&& sameWarnings(activeWarnings, nextWarnings)
				&& sameStrings(activeEscapingClosures, nextEscapingClosures),
			sameScope = sameOptionalStrings(activeSourceScope, nextScope);
		if (sameSettings && sameScope)
			return;
		if (sameSettings && !sameScope) {
			configurationScopes.set(key, nextScope);
			activeSourceScope = nextScope;
			if (replayScopedSources(compiler, nextScope) > 0)
				invalidateWorkspaceIndex();
			return;
		}
		this.documentedPackage = documentedPackage;
		if (activeConfiguration != key) {
			// Typed declarations and frozen FFI models belong to one configuration.
			// `trimConfigurations` bounds how many are kept; updates reach every cached scope that owns the path.
			var selected = configurationCompilers.get(key);
			if (selected == null) {
				if (activeConfiguration == null && key == "default\n" && ffi == null && nextScope == null) {
					if (!compiler.storeLoaded && buildCacheDirectories != null && buildCacheDirectories.length > 0) {
						var warm = createCompiler(null, null, defines, buildCacheDirectories);
						if (warm.storeLoaded) {
							warm.analysisOnly = analysisOnly;
							replayScopedSources(warm, null);
							compiler.retireSources();
							selected = warm;
						} else
							selected = compiler;
					} else
						selected = compiler;
				} else {
					PeakProbe.mark("lsp-configure-new-compiler");
					selected = createCompiler(compiler.exportIdentityState(), ffi, defines, buildCacheDirectories);
					selected.analysisOnly = analysisOnly;
					var replayed = replayScopedSources(selected, nextScope);
					if (PeakProbe.on())
						PeakProbe.mark("lsp-configure-replayed", "sources=" + replayed);
				}
				configurationCompilers.set(key, selected);
			} else if (!sameOptionalStrings(configurationScopes.get(key), nextScope)) {
				replayScopedSources(selected, nextScope);
			}
			configurationScopes.set(key, nextScope);
			compiler = selected;
			activeConfiguration = key;
			configurationOrder.remove(key);
			configurationOrder.push(key);
			trimConfigurations();
			apiBuilder = null;
			apiBuilderProgram = null;
			apiBuilderDeclarations = null;
		} else if (!sameScope) {
			configurationScopes.set(key, nextScope);
			replayScopedSources(compiler, nextScope);
		}
		activeIdentity = identity;
		activeDefines = defines.copy();
		activeNullSafety = nextNullSafety.copy();
		activeSourcePackages = nextSourcePackages.copy();
		activeWarnings = nextWarnings.copy();
		activeEscapingClosures = nextEscapingClosures.copy();
		activeLambdaTrailingValues = recordsLambdaTrailingValues;
		activeSourceScope = nextScope;
		editorDefines = [for (define in defines) define => "1"];
		workspaceIndex.clear();
		invalidateWorkspaceIndex();
		documentationIndex.clear();
		structuralIndex.clear();
		compiler.configure(identity, scopeIdentity, defines);
		compiler.options = compiler.options.withNullSafety(nextNullSafety)
			.withSourcePackages(nextSourcePackages)
			.withLambdaTrailingValues(recordsLambdaTrailingValues)
			.withWarnings(nextWarnings)
			.withEscapingClosures(nextEscapingClosures);
	}

	function replayScopedSources(target:CompilerBase, scope:Null<Array<String>>):Int {
		var changed = 0,
			inScopeModules:Map<String, Bool> = [];
		editorSourcesMutex.acquire();
		var snapshot = [for (path => source in editorSources) {
			path: path,
			text: source.text,
			physicalPath: source.physicalPath
		}];
		editorSourcesMutex.release();
		for (entry in snapshot)
			if (inSourceScope(scope, entry.physicalPath)) {
				var moduleName = ModulePath.fromFile(entry.path);
				inScopeModules.set(moduleName, true);
				var existing = target.modules.get(moduleName);
				if (existing == null || existing.source.path != entry.path || existing.loadedText != entry.text
					|| existing.source.physicalPath != (entry.physicalPath ?? entry.path)) {
					target.update(entry.path, entry.text, null, entry.physicalPath);
					changed++;
				}
			}
		if (scope != null)
			for (entry in snapshot) {
				if (inSourceScope(scope, entry.physicalPath))
					continue;
				var moduleName = ModulePath.fromFile(entry.path);
				if (inScopeModules.exists(moduleName))
					continue;
				var existing = target.modules.get(moduleName);
				if (existing == null || existing.source.isStandardLibrarySource
					|| !existing.isSourceFile())
					continue;
				if (existing.source.path == entry.path
					&& existing.source.physicalPath == (entry.physicalPath ?? entry.path)
					&& removeFrom(target, entry.path, moduleName))
					changed++;
			}
		return changed;
	}

	static function normalizeScope(scope:Null<Array<String>>):Null<Array<String>> {
		if (scope == null)
			return null;
		var normalized = [for (root in scope) comparablePhysicalPath(root)];
		std.Comparison.sort(normalized);
		return normalized;
	}

	static function inSourceScope(scope:Null<Array<String>>, physicalPath:Null<String>):Bool {
		if (scope == null || physicalPath == null)
			return true;
		var candidate = comparablePhysicalPath(physicalPath);
		for (root in scope)
			if (Paths.keyContains(root, candidate))
				return true;
		return false;
	}

	static function sameStrings(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameOptionalStrings(left:Null<Array<String>>, right:Null<Array<String>>):Bool {
		if (left == null || right == null)
			return left == right;
		return sameStrings(left, right);
	}

	static function sameNullSafety(left:Array<compiler.NullSafetyRule>, right:Array<compiler.NullSafetyRule>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].argument() != right[index].argument())
				return false;
		return true;
	}

	static function sameSourcePackages(left:Array<compiler.SourcePackages.SourcePackage>,
			right:Array<compiler.SourcePackages.SourcePackage>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length) {
			var leftEntry = left[index], rightEntry = right[index];
			if (leftEntry.name != rightEntry.name || leftEntry.root != rightEntry.root
				|| !sameStrings(leftEntry.friends, rightEntry.friends))
				return false;
		}
		return true;
	}

	static function sameWarnings(left:Array<compiler.WarningRule>, right:Array<compiler.WarningRule>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].argument() != right[index].argument())
				return false;
		return true;
	}

	public function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.CompilerBase.BaseAnalysisResult
		return analyzeModules(entryModule, token, roots, DeferTyping);

	/** Pull diagnostics need the open documents' bodies and only the signatures of closed imports. */
	public function analyzeOpenDocuments(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.CompilerBase.BaseAnalysisResult
		return analyzeModules(entryModule, token, roots, HeaderOnlyImports);

	function analyzeModules(entryModule:String, token:Null<CancellationToken>, roots:Null<Array<String>>,
			deferring:BodyLoading):compiler.CompilerBase.BaseAnalysisResult {
		requireOwnCompiler();
		lastAnalysisBodyOnly = false;
		var previousSemantic = compiler.state.semanticProgram;
		var previousDeclarationsRevision = previousSemantic == null ? -1 : previousSemantic.declarations.revision;
		try {
			if (PeakProbe.on())
				PeakProbe.mark("lsp-analyze-start", entryModule + " loaded=" + compiler.modules.size());
			var indexedBodies:Null<Map<String, Bool>> = null;
			if (analysisOnly) {
				indexedBodies = [entryModule => true];
				if (roots != null)
					for (root in roots)
						indexedBodies.set(root, true);
			}
			// A module that does not parse is typed as the parser repairs it, so the editor has the typer's facts in it too.
			var result = compiler.analyze(entryModule, token, {
				roots: roots,
				tolerateUnresolved: analysisOnly,
				indexedBodyModules: indexedBodies,
				repairsSyntax: true,
				describesDeclarations: documentedPackage != null,
				// A first analysis answers for the open files before the rest of the program's bodies are typed.
				bodyLoading: analysisOnly && defersImportedBodies ? deferring : Full,
				auditsNoGc: true
			});
			lastAnalysisBodyOnly = keptSemanticProgram(previousSemantic, previousDeclarationsRevision);
			var currentSemantic = compiler.state.semanticProgram;
			if (apiBuilderProgram != null && currentSemantic != apiBuilderProgram
				&& (currentSemantic == null || currentSemantic.declarations != apiBuilderDeclarations)) {
				apiBuilderProgram = null;
				apiBuilderDeclarations = null;
				apiBuilder = null;
			}
			// The closure typed whole with it (the workspace's own modules, not package code) has its diagnostics too: a
			// dependent queued for diagnostics after an edit is usually in it, and analysing each again cost 2-3 s apiece.
			for (name in result.moduleNames) {
				var state = compiler.modules.get(name);
				if (state != null)
					noteTyped(state, false, entryModule, roots);
			}
			recordAnalysisOutcome(entryModule, Succeeded);
			if (roots == null || roots.length == 0) {
				for (name in result.moduleNames) {
					var state = compiler.modules.get(name);
					// A module with bodies left for later has no outcome yet: analysing it types them.
					if (state != null && !state.packageCode && !state.hasDeferredWork())
						recordAnalysisOutcome(name, Succeeded);
				}
			}
			if (PeakProbe.on())
				PeakProbe.mark("lsp-analyze-done", entryModule + " typed=" + result.moduleNames.length + " retyped="
					+ result.retyped.length + " ms=" + Math.round(result.elapsedMs));
			if (workspaceIndexComplete) {
				for (name in result.moduleNames) {
					var state = compiler.modules.get(name),
						cached = state == null ? null : workspaceIndex.get(name);
					if (state != null && (cached == null || cached.revision != state.revision)) {
						invalidateWorkspaceIndex();
						break;
					}
				}
			} else if (workspaceIndexScanActive)
				for (name in result.moduleNames)
					if (!workspaceIndexCoverage.exists(name)) {
						invalidateWorkspaceIndex();
						break;
					}
			return result;
		} catch (cancelled:compiler.core.CancellationError) {
			// Name resolution may have been read from the models the rollback takes back.
			compiler.semanticWorkspace.invalidateResolutionCache();
			throw cancelled;
		} catch (error:CompileError) {
			// The entry's diagnostics are what its own failed analysis found: analysing it again at the same inputRevision
			// fails the same way. The rest of its closure is not marked: a failure can stop before typing a module,
			// which would keep errors of its own unreported.
			recordAnalysisOutcome(outcomeKey(entryModule, roots), Failed(error.diagnostic.format()));
			if (error is KeptFailure) {
				// The program was typed whole all the same: each module of it has its errors, and none needs its syntax recovered.
				lastAnalysisBodyOnly = keptSemanticProgram(previousSemantic, previousDeclarationsRevision);
				for (name in (cast error:KeptFailure).moduleNames) {
					var state = compiler.modules.get(name);
					if (state == null)
						continue;
					noteTyped(state, true, entryModule, roots);
					if (!state.packageCode && !state.hasDeferredWork() && (roots == null || roots.length == 0))
						recordAnalysisOutcome(name, Failed(error.diagnostic.format()));
				}
				if (PeakProbe.on())
					PeakProbe.mark("lsp-analyze-kept", entryModule + " bodyOnly=" + lastAnalysisBodyOnly);
				throw error;
			}
			if (PeakProbe.on())
				PeakProbe.mark("lsp-analyze-failed", entryModule);
			recoverCurrentSyntax(entryModule);
			PeakProbe.mark("lsp-recover-done");
			throw error;
		} catch (error:Exception) {
			var message = '$error';
			if (message == "Stack overflow")
				recordAnalysisOutcome(outcomeKey(entryModule, roots), Failed(message));
			throw error;
		}
	}

	/** Whether the last analysis left the semantic program as it was: it typed bodies alone, or nothing. */
	inline function keptSemanticProgram(previous:Null<compiler.semantic.SemanticProgram>,
			previousDeclarationsRevision:Int):Bool
		return previous != null && compiler.state.semanticProgram == previous
			&& previous.declarations.revision == previousDeclarationsRevision;

	/** What an analysis of `entry` with `roots` leaves on a module it typed: whether it failed, and whether bodies are left. */
	function noteTyped(state:ModuleState, failed:Bool, entry:String, roots:Null<Array<String>>):Void {
		state.inFailedProgram = failed;
		if (state.hasDeferredWork())
			deferredFrom.set(configurationName(), {entry: entry, roots: roots ?? []});
	}

	/**
	 * An analysis a query asks for, of the active configuration: typing what was left out or released. It reports as `analyze`
	 * does, the `@:noGc` audit included, but its errors are the modules' own diagnostics and the query reads what typed.
	 */
	function analyzeForQuery(entryModule:String, token:Null<CancellationToken>, roots:Null<Array<String>>,
			indexedBodies:Map<String, Bool>):Void {
		try {
			compiler.analyze(entryModule, token, {
				roots: roots,
				tolerateUnresolved: analysisOnly,
				indexedBodyModules: indexedBodies,
				repairsSyntax: true,
				describesDeclarations: documentedPackage != null,
				auditsNoGc: true
			});
		} catch (cancelled:compiler.core.CancellationError) {
			// Name resolution may have been read from the models the rollback takes back.
			compiler.semanticWorkspace.invalidateResolutionCache();
			throw cancelled;
		} catch (_:CompileError) {}
	}

	/** Types again the bodies a store released of `modules`, the first the entry, and indexes them. */
	function hydrateReleased(modules:Array<String>, token:Null<CancellationToken>):Void {
		hydratingReleasedBodies = true;
		// Also after an error that is not a diagnostic (a stack overflow): the next query hydrates.
		defer hydratingReleasedBodies = false;
		analyzeForQuery(modules[0], token, modules, [for (name in modules) name => true]);
	}

	function invalidateWorkspaceIndex():Void {
		workspaceIndexComplete = false;
		workspaceIndexScanActive = false;
		workspaceIndexOrder = [];
		workspaceIndexCoverage = [];
		workspaceIndexCursor = 0;
	}

	/**
	 * After a failed analysis of `entryModule`, a module of it left without a current syntax tree gets a model of its current
	 * declarations (`recoverModuleSyntax`), unless the failed typing already left it the real typer's index of what it typed
	 * (`AnalysisTransaction`), as it does once typing was reached, also in a module that does not parse
	 * (`AnalysisRequest.repairsSyntax`). The modules of it are the ones the analysis reached (`attempted`) and the ones the entry reaches
	 * through what each module depends on or imports. Not every module of the workspace: the language server holds the whole
	 * workspace's sources, and recovering all of them once any analysis failed kept about 300 MB of syntax models of modules
	 * no analysis had read.
	 */
	function recoverCurrentSyntax(entryModule:String):Void {
		var pending:Array<ModuleState> = [], queued:Map<String, Bool> = [];
		function enqueue(state:Null<ModuleState>):Void
			if (state != null && !queued.exists(state.name)) {
				queued.set(state.name, true);
				pending.push(state);
			}
		enqueue(compiler.modules.get(entryModule));
		for (state in compiler.modules)
			if (state.ast == null && attempted(state))
				enqueue(state);
		var cursor = 0;
		while (cursor < pending.length) {
			var state = pending[cursor++];
			recoverModuleSyntax(state);
			for (name in state.dependencies)
				enqueue(compiler.modules.get(name));
			var program = effectiveAst(state);
			if (program != null)
				for (imported in program.imports)
					for (dependency in importedModules(imported.path))
						enqueue(dependency);
		}
		compiler.semanticWorkspace.invalidateResolutionCache();
	}

	/** Whether an analysis previously read or failed on this module (making it a candidate for syntax recovery when `ast == null`). */
	static function attempted(state:ModuleState):Bool
		return state.parseVersion > 0 || state.diagnostics.length > 0 || state.lastGoodAst != null;

	/**
	 * The modules an import path names: `pack.Module`, the module of `pack.Module.Type` or `pack.Module.Type.member`,
	 * or a package's modules for `pack.*`.
	 */
	function importedModules(path:String):Array<ModuleState> {
		if (path.endsWith(".*")) {
			var prefix = path.removeSuffix("*"),
				base = path.removeSuffix(".*"),
				direct = compiler.modules.get(base);
			if (direct != null)
				return [direct];
			var split = base.splitOnceLast(".");
			if (split != null && !split.before.isEmpty()) {
				var owner = compiler.modules.get(split.before);
				if (owner != null)
					return [owner];
			}
			return [
				for (name => state in compiler.modules)
					if (name.startsWith(prefix) && name.find(".",
					name.utf8Bytes().textIndex(prefix.byteLength())) == null) state
			];
		}
		var candidate = path;
		while (!candidate.isEmpty()) {
			var found = compiler.modules.get(candidate);
			if (found != null)
				return [found];
			var split = candidate.splitOnceLast(".");
			if (split == null || split.before.isEmpty())
				break;
			candidate = split.before;
		}
		return [];
	}

	/**
	 * The model of `state`'s current declarations, as the parser repairs its source, where no typing reached it: the analysis
	 * failed before (a declaration's error, a module it could not load). Its bodies are typed by the next analysis that gets as
	 * far; nothing is guessed of them from their syntax. The parser's syntax errors are added to the module's.
	 */
	function recoverModuleSyntax(state:ModuleState):Void {
		if (state.ast != null || state.recoveredSemanticModel != null)
			return;
		try {
			var conditional = ConditionalCompilation.process(state.source, editorDefines);
			var tokens = new Lexer(state.source, conditional.text).tokenizeTable();
			var recovered = new Parser(tokens).parseProgramRecovering();
			state.recoveredTokens = tokens;
			state.recoveredAst = recovered.program;
			state.recoveredSemanticModel = new SemanticModel(recovered.program, state.source, state.name,
				state.revision,
				tokens);
			for (diagnostic in recovered.diagnostics) {
				var duplicate = -1;
				for (index in 0...state.diagnostics.length) {
					var existing = state.diagnostics[index];
					if (existing.span.start == diagnostic.span.start && existing.message == diagnostic.message) {
						duplicate = index;
						break;
					}
				}
				if (duplicate < 0)
					state.diagnostics.push(diagnostic);
				else if (state.diagnostics[duplicate].fixes.length == 0 && diagnostic.fixes.length > 0)
					state.diagnostics[duplicate] = diagnostic;
			}
		} catch (_:CompileError) {}
	}

	public function validate(path:String, source:String, entryModule:String,
			?token:CancellationToken):compiler.CompilerBase.BaseValidationResult
		return compiler.validate(path, source, entryModule, token);

	/** The document's diagnostics: its errors, and its warnings at the levels the warning rules give them (`Compiler.warnings`). */
	public function diagnostics(path:String):Array<Diagnostic> {
		var state = stateFor(path);
		return state == null ? [] : moduleDiagnostics(state);
	}

	/** What the editor shows for `state`: its compile's diagnostics, and E1032 for what its package requires documented. */
	public function moduleDiagnostics(state:ModuleState):Array<Diagnostic>
		return shown(state).concat(missingDocumentation(state));

	/**
	 * The package that requires its documentation (`package.documentation`), whose files the editor checks as `haxeon check`
	 * does; null for none. Its analyses make the declarations from the text they analyse
	 * (`AnalysisRequest.describesDeclarations`), which the missing documentation is read from.
	 */
	var documentedPackage:Null<String> = null;

	/**
	 * E1032 for each undocumented declaration of `state`'s API, when it is a module of the package that requires its
	 * documentation (`DocumentationCoverage.ofModule`).
	 */
	function missingDocumentation(state:ModuleState):Array<Diagnostic> {
		var documented = documentedPackage;
		if (documented == null
			|| new compiler.SourcePackages(compiler.options.sourcePackages).packageOf(state.source.physicalPath)
			!= documented)
			return [];
		return DocumentationCoverage.ofModule(compiler, state);
	}

	/** `state`'s diagnostics with each warning at its level (`Compiler.leveledWarning`), the ones turned off left out. */
	function shown(state:ModuleState):Array<Diagnostic> {
		var result:Array<Diagnostic> = [];
		for (diagnostic in state.diagnostics)
			if (!diagnostic.severity.match(Warning))
				result.push(diagnostic);
			else {
				var leveled = compiler.leveledWarning(state, diagnostic);
				if (leveled != null)
					result.push(leveled);
			}
		return result;
	}

	/**
	 * The fixes of the diagnostics of `path` from `start` to `end`: its module's, and `failed`, those of a typing that failed in a
	 * session the service reads (`readsSession`), which its module need not hold.
	 */
	public function codeLenses(path:String):Array<CodeLensItem>
		return LanguageServiceDocumentFeatures.codeLenses(this, path);

	public function codeActions(path:String, start:Int, end:Int, ?failed:Array<Diagnostic>):Array<CodeAction>
		return LanguageServiceCodeActions.codeActions(this, path, start, end, failed);

	public function workspaceSymbols(query:String, ?token:CancellationToken):Array<WorkspaceSymbol>
		return LanguageServiceReferences.workspaceSymbols(this, query, token);

	/** Index a bounded number of workspace files for low-priority editor queries. */
	public function indexWorkspaceSymbolsChunk(limit:Int, ?token:CancellationToken):Bool
		return LanguageServiceReferences.indexWorkspaceSymbolsChunk(this, limit, token);

	public function workspaceSymbolsIndexNeedsWork():Bool
		return LanguageServiceReferences.workspaceSymbolsIndexNeedsWork(this);

	/** Return only indexed workspace candidates; never parse files on a completion request. */
	public function cachedWorkspaceSymbols(query:String, ?token:CancellationToken):WorkspaceCompletionIndex
		return LanguageServiceReferences.cachedWorkspaceSymbols(this, query, token);

	public function resolveWorkspaceSymbol(identity:String, revision:Int):Null<WorkspaceSymbol>
		return LanguageServiceReferences.resolveWorkspaceSymbol(this, identity, revision);

	public function inlayHints(path:String, start:Int, end:Int, ?token:CancellationToken):Array<InlayHint>
		return LanguageServiceDocumentFeatures.inlayHints(this, path, start, end, token);

	public function prepareCallHierarchy(path:String, position:Int):Null<CallHierarchyItem>
		return LanguageServiceNavigation.prepareCallHierarchy(this, path, position);

	public function incomingCalls(identity:String, revision:Int, ?token:CancellationToken):Array<CallHierarchyRelation>
		return LanguageServiceNavigation.incomingCalls(this, identity, revision, token);

	public function outgoingCalls(identity:String, revision:Int, ?token:CancellationToken):Array<CallHierarchyRelation>
		return LanguageServiceNavigation.outgoingCalls(this, identity, revision, token);

	public function isCallHierarchyCurrent(identity:String, revision:Int):Bool
		return LanguageServiceNavigation.isCallHierarchyCurrent(this, identity, revision);

	/** The call hierarchy item of the symbol `identity` as the modules are now, or null when it is gone or is not callable. */
	public function callHierarchyItem(identity:String):Null<CallHierarchyItem>
		return LanguageServiceNavigation.callHierarchyItem(this, cast identity);

	public function prepareTypeHierarchy(path:String, position:Int):Null<TypeHierarchyItem>
		return LanguageServiceNavigation.prepareTypeHierarchy(this, path, position);

	public function typeSupertypes(identity:String, revision:Int, ?token:CancellationToken):Array<TypeHierarchyItem>
		return LanguageServiceNavigation.typeSupertypes(this, identity, revision, token);

	public function typeSubtypes(identity:String, revision:Int, ?token:CancellationToken):Array<TypeHierarchyItem>
		return LanguageServiceNavigation.typeSubtypes(this, identity, revision, token);

	public function isTypeHierarchyCurrent(identity:String, revision:Int):Bool
		return LanguageServiceNavigation.isTypeHierarchyCurrent(this, identity, revision);

	/** The type hierarchy item of the symbol `identity` as the modules are now, or null when it is gone or is not a class or interface. */
	public function typeHierarchyItem(identity:String):Null<TypeHierarchyItem>
		return LanguageServiceNavigation.typeHierarchyItem(this, cast identity);

	public function foldingRanges(path:String):Array<FoldingRegion>
		return LanguageServiceDocumentFeatures.foldingRanges(this, path);

	/** Edits that format `path` between byte offsets `start` and `end`, with `config` (the file's project setting, ProjectFormat). */
	public function format(path:String, start:Int, end:Int, config:FormatConfig):Array<TextEdit>
		return LanguageServiceDocumentFeatures.format(this, path, start, end, config);

	public function selectionRanges(path:String, positions:Array<Int>):Array<Array<SourceSpan>>
		return LanguageServiceDocumentFeatures.selectionRanges(this, path, positions);

	public function documentLinks(path:String, ?token:CancellationToken):Array<DocumentLink>
		return LanguageServiceDocumentFeatures.documentLinks(this, path, token);

	/** Whether editor spans and typed data belong to the latest source revision, of a program that has no errors. */
	public function isCurrent(path:String):Bool {
		var state = stateFor(path);
		return state != null && state.ast != null && state.lastGoodRevision == state.revision && !state.inFailedProgram;
	}

	/** Current syntax facts remain safe for navigation when dependency typing fails. */
	public function hasCurrentSyntax(path:String):Bool {
		var state = stateFor(path),
			model = state == null ? null : modelOf(state);
		return state != null && model != null && model.revision == state.revision;
	}

	public function documentSymbols(path:String):Array<DocumentSymbol>
		return LanguageServiceReferences.documentSymbols(this, path);

	public function complete(path:String, position:Int, ?token:CancellationToken):Array<CompletionItem>
		return LanguageServiceCompletion.complete(this, path, position, token);

	public function completeResult(path:String, position:Int, ?token:CancellationToken,
			allowPartialWorkspaceIndex:Bool = false):CompletionResult
		return LanguageServiceCompletion.completeResult(this, path, position, token, allowPartialWorkspaceIndex);

	public function tryFastDotComplete(path:String, position:Int, ?token:CancellationToken):Null<CompletionResult>
		return LanguageServiceCompletion.tryFastDotComplete(this, path, position, token);

	public function resolveCompletion(path:String, identity:String, revision:Int,
			?importPath:String):Null<ResolvedCompletion>
		return LanguageServiceCompletion.resolveCompletion(this, path, identity, revision, importPath);

	public function documentHighlights(path:String, position:Int, ?token:CancellationToken):Array<DocumentHighlight>
		return LanguageServiceReferences.documentHighlights(this, path, position, token);

	/** The tokens of `path` in order, or, given `from` and `to` (byte offsets), those that touch that range. */
	public function semanticTokens(path:String, ?token:CancellationToken, from:Int = 0,
			to:Int = 0x7fffffff):Array<SemanticToken>
		return LanguageServiceReferences.semanticTokens(this, path, token, from, to);

	public function hover(path:String, position:Int):Null<String>
		return LanguageServiceNavigation.hover(this, path, position);

	public function hoverDocumentation(path:String, position:Int):Null<SymbolDocumentation>
		return LanguageServiceNavigation.hoverDocumentation(this, path, position);

	public function signatureHelp(path:String, position:Int):Null<SignatureHelp>
		return LanguageServiceNavigation.signatureHelp(this, path, position);

	/**
	 * The API model's description of the declaration symbol `id` (`ApiModelBuilder`), from the semantic program the last
	 * analysis kept: a type, or a member of a type or of a module. Null for a local or a type parameter, or for a declaration
	 * that program does not have (one an edit added since), which the index then describes.
	 */
	function apiEntry(id:SemanticSymbolId):Null<ApiEntry> {
		var semantic = compiler.state.semanticProgram, resolved = compiler.semanticWorkspace.indexedSymbol(id);
		if (semantic == null || resolved == null)
			return null;
		if (apiBuilderProgram != semantic
			&& (apiBuilderDeclarations != semantic.declarations
			|| apiBuilderDeclarationsRevision != semantic.declarations.revision)) {
			apiBuilder = ApiModelBuilder.of(semantic, compiler.modules);
			apiBuilderProgram = semantic;
			apiBuilderDeclarations = semantic.declarations;
			apiBuilderDeclarationsRevision = semantic.declarations.revision;
		} else if (apiBuilderProgram != semantic) {
			apiBuilderProgram = semantic;
		}
		var builder = apiBuilder;
		if (builder == null)
			return null;
		var module = resolved.state.name,
			split = module.splitOnceLast("."),
			packageName = split == null ? null : split.before,
			moduleAst = effectiveAst(resolved.state),
			symbol = resolved.symbol;
		function typePath(local:String):String {
			var ast = moduleAst;
			return ast == null ? ModuleCanonicalizer.qualifiedTypeName(packageName, local)
				: ModuleCanonicalizer.declaredTypePath(module, ast, local);
		}
		return switch symbol.kind {
			case DeclarationKind.Class | DeclarationKind.Interface | DeclarationKind.Enum | DeclarationKind.Abstract
				| DeclarationKind.Alias:
				var declaration = builder.typeNamed(typePath(symbol.name));
				declaration == null ? null : TypeEntry(declaration);
			case DeclarationKind.Member | DeclarationKind.EnumCase:
				var member = symbol.name.splitOnceLast("."),
					owner = member == null ? null : builder.typeNamed(typePath(member.before)),
					name = member == null ? symbol.name : member.after,
					found:Null<ApiMember> = null;
				if (owner != null)
					for (member in owner.members)
						if (member.name == name && found == null && member.kind != "operator"
							&& member.kind != "conversion")
							found = member;
				found == null || owner == null ? null : MemberEntry(found, owner.path);
			case DeclarationKind.Function:
				var member = builder.moduleMember(module, symbol.name);
				member == null ? null : MemberEntry(member, null);
			case _:
				null;
		};
	}

	/** What a call of the symbol `id` takes: its function, or a type's constructor. */
	function apiCallable(id:SemanticSymbolId):Null<ApiMember> {
		return switch apiEntry(id) {
			case MemberEntry(member, _):
				member.arguments == null ? null : member;
			case TypeEntry(declaration):
				var constructor:Null<ApiMember> = null;
				for (member in declaration.members)
					if (member.kind == "constructor" && constructor == null)
						constructor = member;
				constructor;
			case null:
				null;
		};
	}

	public function definition(path:String, position:Int):Null<SymbolLocation>
		return LanguageServiceNavigation.definition(this, path, position);

	/**
		Syntax-backed definition fallback for a name on an `import` or `using` line at byte offset `position`,
		resolved against the compiler's loaded/stdlib modules and their parsed ASTs.
	 **/
	public function importDefinition(path:String, position:Int):Null<SymbolLocation>
		return LanguageServiceNavigation.importDefinition(this, path, position);

	/**
		Syntax-backed hover fallback for a name on an `import` or `using` line at byte offset `position`,
		resolved against the compiler's loaded/stdlib modules and their parsed ASTs.
	 **/
	public function importHover(path:String, position:Int):Null<String>
		return LanguageServiceNavigation.importHover(this, path, position);

	public function typeDefinition(path:String, position:Int, ?token:CancellationToken):Null<SymbolLocation>
		return LanguageServiceNavigation.typeDefinition(this, path, position, token);

	public function implementations(path:String, position:Int, ?token:CancellationToken):Array<SymbolLocation>
		return LanguageServiceNavigation.implementations(this, path, position, token);

	public function references(path:String, position:Int, ?token:CancellationToken):Array<SymbolLocation>
		return LanguageServiceReferences.references(this, path, position, token);

	public function rename(path:String, position:Int, replacement:String, ?token:CancellationToken):Array<TextEdit>
		return LanguageServiceReferences.rename(this, path, position, replacement, token);

	/** The identifier at `position` of `path` a rename changes, and its text; null where there is none. */
	public function renameTarget(path:String, position:Int):Null<{span:SourceSpan, name:String}>
		return LanguageServiceReferences.renameTarget(this, path, position);

	/** Whether `state` still holds any unit restored from a disk build cache whose body was released. */
	function hasReleasedUnits(state:ModuleState):Bool {
		if (!compiler.storeLoaded)
			return false;
		for (unit in state.units.all)
			if (unit.typed != null && unit.typed.releasedReaches != null)
				return true;
		return false;
	}

	/** Indexes any typed bodies left out of `state` during analysis, once, before a single-document query reads its index. */
	function ensureBodiesIndexed(state:ModuleState, ?token:CancellationToken, ?position:Int):ModuleState {
		if (readsSession) {
			// The session's own analysis typed what the query reads (`CompilerSession.editorQuery`): its model is made here.
			compiler.semanticWorkspace.queriedModel(state, token);
			if (position != null ? indexModuleBodiesAt(state, position, token) : indexModuleBodies(state, token))
				compiler.semanticWorkspace.invalidateResolutionCache();
			return state;
		}
		if (!hydratingReleasedBodies && hasReleasedUnits(state)) {
			hydrateReleased([state.name], token);
			state = compiler.modules.get(state.name) ?? state;
		}
		if (!analysisOnly)
			return state;
		if (state.hasDeferredWork()) {
			typeDeferredBodies(token);
			state = compiler.modules.get(state.name) ?? state;
		}
		// Indexing a body adds its locals and uses, none of which the workspace's name resolution reads
		// (`SemanticWorkspace.ensureResolutionIndexes`): it stays as it is, where rebuilding it from every module's symbols cost each
		// body edit of a large workspace more than its analysis did.
		if (position != null)
			indexModuleBodiesAt(state, position, token);
		else
			indexModuleBodies(state, token);
		return state;
	}

	/**
		Indexes only the unindexed typed body (plus its lambdas) whose span contains `position`.
		Avoids indexing 150+ untouched methods in a large file on a single-cursor hover/completion/definition.
	 **/
	function indexModuleBodiesAt(state:ModuleState, position:Int, ?token:CancellationToken):Bool {
		var model = bodyModel(state), unindexed = unindexedBodies(state);
		if (model == null || unindexed == null)
			return false;
		if (Maps.isEmpty(unindexed))
			return false;
		var matched:Array<String> = [],
			matchedOrigins:Map<String, Bool> = [];
		for (name in unindexed.keys()) {
			var fn = typedBody(state, name);
			if (fn != null && position >= fn.span.start && position <= fn.span.end) {
				matched.push(name);
				matchedOrigins.set(fn.name, true);
				if (fn.origin != null)
					matchedOrigins.set(fn.origin, true);
			}
		}
		if (matched.length == 0)
			return false;
		// Also include any lambdas belonging to the matched enclosing function(s).
		for (name in unindexed.keys()) {
			var fn = typedBody(state, name);
			if (fn != null && fn.origin != null && matchedOrigins.exists(fn.origin) && matched.indexOf(name) < 0)
				matched.push(name);
		}
		var indexed = false;
		for (name in matched) {
			if (token != null)
				token.check();
			var fn = typedBody(state, name);
			unindexed.remove(name);
			if (fn != null) {
				indexed = true;
				model.index.indexTypedFunction(fn, compiler.semanticWorkspace.resolveSymbolId,
					compiler.semanticWorkspace.resolveEnumCaseId);
			}
		}
		return indexed;
	}

	/**
	 * By configuration, the entry and roots of an analysis that left bodies for later, to type them as it would have.
	 */
	final deferredFrom:Map<String, {entry:String, roots:Array<String>}> = [];

	/** Whether an analysis left bodies that no analysis has typed since. */
	public function hasDeferredBodies():Bool {
		if (!deferredFrom.exists(configurationName()))
			return false;
		for (state in compiler.modules)
			if (state.hasDeferredWork())
				return true;
		return false;
	}

	/**
	 * Types the bodies an analysis left for later (`AnalysisRequest.bodyLoading`), for what reads the whole program. Their
	 * index stays left out, for the query that reads it to make.
	 */
	public function typeDeferredBodies(?token:CancellationToken):Void {
		var from = deferredFrom.get(configurationName());
		if (from == null || readsSession)
			return;
		var deferred = [for (state in compiler.modules) if (state.hasDeferredWork()) state.name];
		if (deferred.length == 0)
			return;
		std.Comparison.sort(deferred);
		var roots = [for (root in from.roots) if (compiler.modules.exists(root)) root];
		analyzeForQuery(compiler.modules.exists(from.entry) ? from.entry : deferred[0], token, roots.concat(deferred),
			[]);
	}

	/**
		Indexes the typed bodies analyses left out (`AnalysisRequest.indexedBodyModules`), for a query that reads every
		module's index: references, rename, implementations and the call hierarchy. The first such query pays what each
		analysis saved. Over a session (`readsSession`) the session's own analysis typed the bodies the query reads
		(`compiler.service.EditorQueries`), and only the program's own modules are indexed: no use of the program's
		declarations is in the standard library or a package, and their models would be made on demand for nothing.
	 **/
	function indexLeftOutBodies(?token:CancellationToken):Void {
		typeDeferredBodies(token);
		if (!hydratingReleasedBodies && !readsSession) {
			var releasedModules:Array<String> = [];
			for (state in compiler.modules) {
				if (token != null)
					token.check();
				if (!state.source.isStandardLibrarySource && state.isSourceFile()
					&& hasReleasedUnits(state))
					releasedModules.push(state.name);
			}
			if (releasedModules.length > 0) {
				std.Comparison.sort(releasedModules);
				hydrateReleased(releasedModules, token);
			}
		}
		var indexed = false;
		try {
			for (state in compiler.modules) {
				if (token != null)
					token.check();
				if (readsSession && !isProgramModule(state))
					continue;
				if (indexModuleBodies(state, token))
					indexed = true;
			}
		} catch (error:Exception) {
			if (readsSession)
				compiler.semanticWorkspace.invalidateResolutionCache();
			throw error;
		}
		// Over a session the models indexed are made on demand: a module without one until now had none of its symbols read.
		if (indexed && readsSession)
			compiler.semanticWorkspace.invalidateResolutionCache();
		if (token != null)
			token.check();
	}

	/** Whether `state` is one of the program's own modules: a source file outside the standard library and packages. */
	public static function isProgramModule(state:ModuleState):Bool
		return state.isSourceFile() && !state.source.isStandardLibrarySource && !state.packageCode;

	/**
		Indexes the bodies `state`'s analysis left out, checking `token` between functions so no function is ever
		half-indexed, and returns whether any body was indexed.
	 **/
	function indexModuleBodies(state:ModuleState, ?token:CancellationToken):Bool {
		var model = bodyModel(state), unindexed = unindexedBodies(state);
		if (model == null || unindexed == null)
			return false;
		if (Maps.isEmpty(unindexed))
			return false;
		var indexed = false;
		for (name in [for (name in unindexed.keys()) name]) {
			if (token != null)
				token.check();
			var fn = typedBody(state, name);
			unindexed.remove(name);
			if (fn != null) {
				indexed = true;
				model.index.indexTypedFunction(fn, compiler.semanticWorkspace.resolveSymbolId,
					compiler.semanticWorkspace.resolveEnumCaseId);
			}
		}
		return indexed;
	}

	/** The model whose bodies `state`'s analyses left out are indexed into: the module's, or the one made on demand for it. */
	function bodyModel(state:ModuleState):Null<compiler.semantic.SemanticModel>
		return (readsSession
			&& state.semanticModel == null) ? compiler.semanticWorkspace.queriedModel(state) : state.semanticModel;

	/** The typed function `name` of `state` that `bodyModel` indexes: the module's, or the one its model made on demand reads. */
	function typedBody(state:ModuleState, name:String):Null<compiler.types.TypedAst.TypedFunction>
		return (readsSession
			&& state.semanticModel == null) ? compiler.semanticWorkspace.editorBody(state, name) : state.units
			.typed(name);

	/** The bodies `bodyModel` has not indexed yet (`ModuleState.unindexedBodies`, `EditorModels.unindexedBodies`). */
	function unindexedBodies(state:ModuleState):Null<Map<String, Bool>>
		return readsSession && state.semanticModel == null
			? compiler.semanticWorkspace.unindexedEditorBodies(state) : state.unindexedBodies();

	/** `state`'s tokens: its own (`effectiveTokens`), or, in a session's (`readsSession`), those of the model made for a query. */
	function tokensOf(state:ModuleState):TokenTable {
		var own = effectiveTokens(state);
		if (own.length > 0 || !readsSession || effectiveSemanticModel(state) != null)
			return own;
		var model = compiler.semanticWorkspace.queriedModel(state);
		return model == null ? own : model.index.tokens;
	}

	/**
	 * `state`'s semantic model for a query in it: its own (current, recovered or last good), or, in a session's
	 * (`readsSession`), the one made on demand with its tokens (`SemanticWorkspace.queriedModel`).
	 */
	function modelOf(state:ModuleState):Null<compiler.semantic.SemanticModel> {
		var own = effectiveSemanticModel(state);
		return own != null || !readsSession ? own : compiler.semanticWorkspace.queriedModel(state);
	}

	function semanticQuery(path:String, position:Int, ?qualifier:String):Null<SemanticQueryContext> {
		var state = stateFor(path);
		if (state == null)
			return null;
		state = ensureBodiesIndexed(state, null, position);
		var model = modelOf(state);
		return model == null ? null : {
			state: state,
			model: model,
			symbol: model.index.symbolIdAt(position),
			completion: model.index.completionContext(position, qualifier),
			stale: snapshotRevision(state) != state.revision
		};
	}

	static function sourceName(name:String):String {
		var separator = name.findLast(".");
		return separator == null ? name : name.slice(name.indexAfter(separator));
	}

	function documentationFor(state:ModuleState, span:SourceSpan):SymbolDocumentation {
		var cached = documentationIndex.get(state.name);
		if (cached == null || cached.revision != state.revision) {
			cached = {revision: state.revision, comments: DocumentationTools.scan(state.source)};
			documentationIndex.set(state.name, cached);
		}
		return DocumentationTools.forSpan(state.source, cached.comments, span);
	}

	static function tagResults<T:SnapshotTagged>(results:Array<T>, state:ModuleState):Void {
		var revision = snapshotRevision(state),
			stale = revision != state.revision;
		for (result in results) {
			result.revision = revision;
			result.stale = stale;
		}
	}

	static function snapshotRevision(state:ModuleState):Int
		return state.ast != null || state.recoveredSemanticModel != null ? state.revision : state.lastGoodRevision;

	function stateFor(path:String):Null<ModuleState>
		return compiler.moduleForPath(path);

	static function effectiveAst(state:ModuleState):Null<compiler.syntax.Ast.AstProgram>
		return state.ast != null ? state.ast : state.recoveredAst != null ? state.recoveredAst : state.lastGoodAst;

	/**
	 * `state`'s declarations where no analysis gave it an AST (a module only read, never built): its source parsed as a build
	 * would, conditional compilation included, repaired where it does not parse; null when it does not lex.
	 */
	function parsedAst(state:ModuleState):Null<compiler.syntax.Ast.AstProgram> {
		var ast = effectiveAst(state);
		if (ast != null)
			return ast;
		var borrowed = false;
		try {
			var conditional = ConditionalCompilation.process(state.source, editorDefines),
				tokens = new Lexer(state.source, conditional.text).tokenizeTable(true);
			borrowed = true;
			var parsed = try new Parser(tokens).parseDeclarationsOnly() catch (_:CompileError) new Parser(tokens)
				.parseProgramRecovering()
				.program;
			Lexer.releaseBorrowed();
			return parsed;
		} catch (_:CompileError) {
			if (borrowed)
				Lexer.releaseBorrowed();
			return null;
		}
	}

	static function effectiveTokens(state:ModuleState):TokenTable
		return state.ast != null ? state.tokens : state.recoveredAst != null
			? state.recoveredTokens : state.lastGoodTokens;

	static function effectiveSemanticModel(state:ModuleState):Null<compiler.semantic.SemanticModel>
		return state.ast != null ? state.semanticModel : state.recoveredSemanticModel != null
			? state.recoveredSemanticModel : state.lastGoodSemanticModel;

	static function identifierPrefix(source:SourceFile, position:Int):String {
		var end = position < 0 ? 0 : position > source.bytes.length ? source.bytes.length : position, start = end;
		while (start > 0 && isIdentifierPart(source.bytes.get(start - 1)))
			start--;
		return source.slice(start, end);
	}

	public static function memberQualifier(source:SourceFile, position:Int, qualified:Bool = false):Null<String> {
		var end = position < 0 ? 0 : position > source.bytes.length ? source.bytes.length : position, start = end;
		while (start > 0 && isIdentifierPart(source.bytes.get(start - 1)))
			start--;
		if (start == 0 || source.bytes.get(start - 1) != ".".code)
			return null;
		var qualifierEnd = start - 1, qualifierStart = qualifierEnd;
		while (qualifierStart > 0 && isIdentifierPart(source.bytes.get(qualifierStart - 1)))
			qualifierStart--;
		if (qualified)
			while (qualifierStart >= 2 && source.bytes.get(qualifierStart - 1) == ".".code
				&& isIdentifierPart(source.bytes.get(qualifierStart - 2))) {
				qualifierStart -= 2;
				while (qualifierStart > 0 && isIdentifierPart(source.bytes.get(qualifierStart - 1)))
					qualifierStart--;
			}
		return source.slice(qualifierStart, qualifierEnd);
	}

	static inline function isIdentifierPart(code:Int):Bool
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code == 95;

	static inline function isIdentifierStart(code:Int):Bool
		return (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code == 95;

	/** `type` as written, each name `names` maps (a type parameter bound by a receiver) replaced by what it maps to. */
	static function typeName(type:Null<AstType>, ?names:Map<String, String>):String {
		// Syntax-only indexes may not have an inferred field/argument type yet.
		// Use the same display placeholder as an explicit InferredType node.
		if (type == null)
			return "_";
		return switch type {
			case ErrorType(_): "_";
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case InferredType: "_";
			case NativeAbstractType(declaration, tag): '$declaration<"$tag">';
			case NamedType(name): names == null ? name : names.get(name) ?? name;
			case AppliedType(name,
				arguments): '$name<${[for (argument in arguments) typeName(argument, names)].join(",")}>';
			case ArrayType(element): 'Array<${typeName(element, names)}>';
			case MapType(key, value): 'Map<${typeName(key, names)},${typeName(value, names)}>';
			case NullableType(element): 'Null<${typeName(element, names)}>';
			case FunctionType(arguments,
				result,
				_): '(${[for (argument in arguments) typeName(argument, names)].join(",")})->${typeName(result, names)}';
			case AnonymousType(fields): '{${[for (field in fields) (field.optional ? "?" : "") + field.name + ":" + typeName(field.type, names)].join(",")}}';
		};
	}

	/**
	 * The type of `field` of class `owner` (as `ast` names it) as text: its annotation, or the type typing gave it
	 * (`SemanticIndex.inferredFieldTypes`), `_` until it has one.
	 */
	static function fieldTypeText(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, owner:String,
			field:compiler.syntax.Ast.AstField):String {
		var type = field.type;
		if (type != null)
			return typeName(type);
		var model = effectiveSemanticModel(state),
			inferred = model == null
				? null
				: model.index.inferredFieldTypes.get(ModuleCanonicalizer.declaredTypePath(state.name, ast, owner) + "."
				+ field.name);
		return inferred == null ? "_" : compilerTypeName(inferred);
	}

	/**
	 * The signature typing gave `fn`, a method of class `owner` (as `ast` names it) or, without one, a module function, when its
	 * source leaves part of it to its body (`SemanticIndex.inferredSignatures`); null otherwise, or until it has one.
	 */
	static function inferredSignature(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, owner:Null<String>,
			fn:compiler.syntax.Ast.AstFunction):Null<compiler.types.DeclarationTypes.InferredSignature> {
		if (!compiler.syntax.AstFunctions.leavesSignatureToInference(fn))
			return null;
		// A module of a build session has no model of its own: its session record keeps what its typing inferred.
		var model = effectiveSemanticModel(state);
		if (owner != null)
			return inferredFor(state, model,
				ModuleCanonicalizer.declaredTypePath(state.name, ast, owner) + "." + fn.name);
		var qualified = inferredFor(state, model, state.name + "." + fn.name);
		return qualified != null ? qualified : inferredFor(state, model, fn.name);
	}

	/** The signature typing inferred for `key`: as `model` holds it, else as `state`'s session record does. */
	static function inferredFor(state:ModuleState, model:Null<compiler.semantic.SemanticModel>,
			key:String):Null<compiler.types.DeclarationTypes.InferredSignature> {
		return model != null ? model.index.inferredSignatures.get(key) : state.inferredSignature(key);
	}

	/** `fn`'s result type as text: its annotation, or the one typing gave it. */
	static function resultText(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, owner:Null<String>,
			fn:compiler.syntax.Ast.AstFunction):String {
		var signature = inferredSignature(state, ast, owner, fn),
			inferred = signature == null ? null : signature.result;
		return inferred == null ? typeName(fn.result) : compilerTypeName(inferred);
	}

	/** `name(arguments):result` for the method `fn` of class `owner`, with the types typing gave its unannotated parts. */
	static function methodDetail(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, owner:Null<String>,
			fn:compiler.syntax.Ast.AstFunction):String {
		var signature = inferredSignature(state, ast, owner, fn),
			arguments = [for (index in 0...fn.arguments.length) {
				var inferred = (signature == null
					|| index >= signature.arguments.length) ? null : signature.arguments[index];
				inferred == null ? typeName(fn.arguments[index].type) : compilerTypeName(inferred);
			}];
		return '${fn.name}(${arguments.join(",")}):${resultText(state, ast, owner, fn)}';
	}

	static function compilerTypeName(type:CompilerType):String
		return compiler.semantic.SemanticSignature.display(type);
}
