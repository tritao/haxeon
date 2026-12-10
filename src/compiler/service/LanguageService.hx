package compiler.service;

import compiler.backend.BackendTargets;

import compiler.core.Maps;
import compiler.core.Paths;
import compiler.core.PeakProbe;
import compiler.modules.ModuleReachability;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.Compiler.CompileResult;
import compiler.Compiler;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Diagnostic;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.documentation.ApiModel.ApiDeclaration;
import compiler.documentation.ApiModel.ApiMember;
import compiler.documentation.ApiModelBuilder;
import compiler.documentation.DocumentationCoverage;
import compiler.documentation.ApiText;
import compiler.documentation.Documentation.DocumentationComment;
import compiler.documentation.Documentation.DocumentationTools;
import compiler.documentation.Documentation;
import compiler.formatter.FormatConfig;
import compiler.formatter.Formatter;
import compiler.modules.ModulePath;
import compiler.modules.ModuleState;
import compiler.semantic.EnumConstants;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticIndex.SemanticCompletionContext;
import compiler.semantic.SemanticIndex.SemanticSymbolId;
import compiler.semantic.SemanticModel;
import compiler.semantic.TypeStatics;
import compiler.syntax.AstPredicates;
import compiler.syntax.Ast.AstType;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.Token.TokenKind;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex.DeclarationKind;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.core.StdlibNames;

/** Editor-facing declaration summary, optionally marked as stale. */
typedef DocumentSymbol = {
	final ?revision:Int;
	final ?stale:Bool;
	final name:String;
	final kind:String;
	final detail:String;
	final span:SourceSpan;
}

/** Editor completion candidate derived from the effective compiler snapshot. */
typedef CompletionItem = {
	final ?revision:Int;
	final ?stale:Bool;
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

typedef CodeAction = {
	final id:String;
	final title:String;
	final diagnostic:Diagnostic;
	final edits:Array<TextEdit>;

	/** Whether the action is the one fix for its diagnostic, which an editor may apply without asking: not one of several imports. */
	final preferred:Bool;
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

private typedef StructuralIndexEntry = {
	final revision:Int;
	final folds:Array<FoldingRegion>;
	final containers:Array<SourceSpan>;
}

private typedef WorkspaceIndexEntry = {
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
	final ?revision:Int;
	final ?stale:Bool;
	final ?documentation:String;
	final ?parameterDocumentation:Array<Null<String>>;
}

/** What the API model says about a declaration symbol: a type, or a member of a type or of a module. */
private enum ApiEntry {
	TypeEntry(declaration:ApiDeclaration);
	/** A member, and the type that declares it (null for a module's). */
	MemberEntry(member:ApiMember, owner:Null<String>);
}

private typedef SemanticQueryContext = {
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
class LanguageService {
	static inline final MAX_COMPLETION_ITEMS = 200;
	static inline final MAX_REFERENCE_RESULTS = 10000;

	public var compiler(default, null):Compiler;

	final editorSources:Map<String, {text:String, physicalPath:Null<String>}> = [];
	final compilerPathByPhysical:Map<String, String> = [];
	final physicalPathByModule:Map<String, String> = [];
	#if (target.threaded && !eval)
	final editorSourcesMutex = new sys.thread.Mutex();
	#end
	final configurationCompilers:Map<String, Compiler> = [];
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
	var activeSourceScope:Null<Array<String>> = null;

	/**
		How many project configurations keep their compiler, the active one included. Keeping two avoids cold-compile
		ping-pong in two-project workspaces while keeping memory bounded; going back to an evicted configuration types
		that configuration's closure again.
	**/
	public var configurationCompilerLimit = 2;

	/** Evicts inactive cached configuration compilers whose keys fail `keep`, keeping the active compiler. */
	public function pruneInactiveConfigurations(keep:String->Bool):Void {
		var index = configurationOrder.length;
		while (index-- > 0) {
			var key = configurationOrder[index];
			if (key == activeConfiguration || keep(key))
				continue;
			configurationOrder.splice(index, 1);
			configurationCompilers.remove(key);
			configurationScopes.remove(key);
			analysisOutcomes.remove(key);
		}
	}

	/** Collects modules depending on `module` across the active and cached configuration compilers. */
	public function dependentModulesAcrossConfigurations(module:String):Array<String> {
		var seen:Map<String, Bool> = [],
			result:Array<String> = [];
		function addFrom(target:Compiler):Void {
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
		Recorded analysis outcomes per configuration key at the compiler's `inputRevision`: any source edit, removal,
		embedded-input refresh, define or configuration change advances `inputRevision`, so stale entries miss automatically.
	**/
	final analysisOutcomes:Map<String, {revision:Int, outcomes:Map<String, AnalysisOutcome>}> = [];

	/**
		The cached outcome of analysing `entryModule` in the active configuration at the compiler's current `inputRevision`,
		or null when it has not been analysed since inputs last changed.
	**/
	public function cachedAnalysisOutcome(entryModule:String):Null<AnalysisOutcome> {
		var key = activeConfiguration ?? "default",
			entry = analysisOutcomes.get(key);
		if (entry == null || entry.revision != compiler.state.queries.inputRevision)
			return null;
		return entry.outcomes.get(entryModule);
	}

	function recordAnalysisOutcome(entryModule:String, outcome:AnalysisOutcome):Void {
		var key = activeConfiguration ?? "default",
			revision = compiler.state.queries.inputRevision,
			entry = analysisOutcomes.get(key);
		if (entry == null || entry.revision != revision) {
			entry = {revision: revision, outcomes: []};
			analysisOutcomes.set(key, entry);
		}
		entry.outcomes.set(entryModule, outcome);
	}

	/**
	 * The source text currently loaded in the service for `physicalPath`, or null if not loaded.
	 * Safe to call from the LSP stdin reader thread without touching disk or racing with compilation.
	 */
	public function loadedSource(physicalPath:String):Null<String> {
		var key = comparablePhysicalPath(physicalPath);
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
		var compilerPath = compilerPathByPhysical.get(key),
			entry = compilerPath == null ? null : editorSources.get(compilerPath),
			text = entry == null ? null : entry.text;
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
		return text;
	}

	/** Whether `path` is already loaded with the exact same `source` and `physicalPath` in both the service and active compiler. */
	public function hasUnchangedSource(path:String, source:String, ?physicalPath:String):Bool {
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
		var known = editorSources.get(path);
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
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
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
		var found = physicalPathByModule.get(module);
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
		return found;
	}

	/** All non-placeholder module names known across loaded editor sources and the active compiler. */
	public function knownModules():Array<String> {
		var seen:Map<String, Bool> = [];
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
		for (module in physicalPathByModule.keys())
			seen.set(module, true);
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
		for (name => state in compiler.modules)
			if (!ModuleReachability.isPlaceholder(state))
				seen.set(name, true);
		var result = [for (name in seen.keys()) name];
		result.sort(Reflect.compare);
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
	final structuralIndex:Map<String, StructuralIndexEntry> = [];
	var editorDefines:Map<String, String> = [];

	/** Whether the most recent `analyze` call completed via the body-only/no-op fast path without changing any declaration. */
	public var lastAnalysisBodyOnly(default, null):Bool = false;

	/**
	 * The standard library every configuration compiles with: the SDK's, which `haxeon lsp` and `haxeon lint` name
	 * (`build.HaxeonSdk.stdlib`), or the checkout's for its tools and tests.
	 */
	public final stdlib:String;

	/** Whether analyses record `TypedProgram.lambdaTrailingValues` (`CompileOptions.lambdaTrailingValues`), for the typed lint. */
	public var recordsLambdaTrailingValues = false;

	/**
		Whether the service only analyses, as the language server does: its compilers make no IR objects
		(`Compiler.analysisOnly`), and `compile` throws.
	**/
	public final analysisOnly:Bool;

	/** Optional explicit build cache override (`--build-cache=<dir>|off|on`), or null for env / project discovery. */
	public final buildCache:Null<String>;

	/** Optional explicit base cache override (`--base-cache=<dir>|off`), or null for env / SDK discovery. */
	public final baseCache:Null<String>;

	/** Whether the active compiler was warm-booted from a disk build cache or SDK base cache. */
	public var storeLoaded(get, never):Bool;

	inline function get_storeLoaded():Bool
		return compiler.storeLoaded;

	var hydratingReleasedBodies = false;

	public function new(stdlib:String, ?identityState:haxe.io.Bytes, analysisOnly = false, ?buildCache:String,
			?baseCache:String) {
		this.stdlib = stdlib;
		this.analysisOnly = analysisOnly;
		this.buildCache = buildCache;
		this.baseCache = baseCache;
		compiler = identityState == null
			? createCompiler(null, null, BackendTargets.defines("hl"), null)
			: new Compiler(stdlib, identityState);
		compiler.analysisOnly = analysisOnly;
	}

	function createCompiler(identityState:Null<haxe.io.Bytes>, ffi:Null<compiler.ffi.FfiRegistry.FfiConfiguration>,
			defines:Array<String>, projectCacheDirectories:Null<Array<String>>):Compiler {
		var stored = BuildCacheLoader.load(stdlib, defines, ffi, buildCache, baseCache, projectCacheDirectories);
		if (stored != null) {
			try {
				var warm = new Compiler(stdlib, null, ffi, stored);
				if (warm.storeLoaded) {
					if (PeakProbe.on())
						PeakProbe.mark("lsp-warm-boot-store-loaded");
					return warm;
				}
			} catch (_:compiler.query.QueryStore.StoreUnreadable) {}
		}
		return new Compiler(stdlib, identityState, ffi);
	}

	/**
	 * Sets the module at compiler path `path` to `source`. `physicalPath` is the file on disk, which decides the package it
	 * belongs to (`SourcePackages`): where its `internal` declarations may be used, and whether it requires documentation.
	 */
	public function update(path:String, source:String, ?physicalPath:String):ModuleState {
		var moduleName = ModulePath.fromFile(path),
			nextKey = comparablePhysicalPath(physicalPath ?? path);
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
		var known = editorSources.get(path);
		if (known != null) {
			var previousKey = comparablePhysicalPath(known.physicalPath ?? path);
			if (previousKey != nextKey && compilerPathByPhysical.get(previousKey) == path)
				compilerPathByPhysical.remove(previousKey);
		}
		editorSources.set(path, {text: source, physicalPath: physicalPath});
		compilerPathByPhysical.set(nextKey, path);
		physicalPathByModule.set(moduleName, physicalPath ?? path);
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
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
		var name = ModulePath.fromFile(path);
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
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
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
		for (candidate in configurationCompilers)
			if (candidate != compiler)
				candidate.remove(path);
		var removed = compiler.remove(path);
		if (removed) {
			workspaceIndex.remove(name);
			documentationIndex.remove(name);
			structuralIndex.remove(name);
			invalidateWorkspaceIndex();
		}
		return removed || known != null;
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
		var key = scopeIdentity + "\n" + ffiIdentity,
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
			// Keep at most configurationCompilerLimit of them; updates reach every cached scope that owns the path.
			var selected = configurationCompilers.get(key);
			if (selected == null) {
				if (activeConfiguration == null && key == "default\n" && ffi == null && nextScope == null) {
					if (!compiler.storeLoaded && buildCacheDirectories != null && buildCacheDirectories.length > 0) {
						var warm = createCompiler(null, null, defines, buildCacheDirectories);
						if (warm.storeLoaded) {
							warm.analysisOnly = analysisOnly;
							replayScopedSources(warm, null);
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
			var limit = configurationCompilerLimit < 1 ? 1 : configurationCompilerLimit;
			while (configurationOrder.length > limit) {
				var evicted = configurationOrder.shift();
				if (evicted != null) {
					configurationCompilers.remove(evicted);
					configurationScopes.remove(evicted);
					analysisOutcomes.remove(evicted);
				}
			}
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

	function replayScopedSources(target:Compiler, scope:Null<Array<String>>):Int {
		var changed = 0,
			inScopeModules:Map<String, Bool> = [];
		#if (target.threaded && !eval)
		editorSourcesMutex.acquire();
		#end
		var snapshot = [for (path => source in editorSources) {
			path: path,
			text: source.text,
			physicalPath: source.physicalPath
		}];
		#if (target.threaded && !eval)
		editorSourcesMutex.release();
		#end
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
					|| ModuleReachability.isPlaceholder(existing))
					continue;
				if (existing.source.path == entry.path
					&& existing.source.physicalPath == (entry.physicalPath ?? entry.path)
					&& target.remove(entry.path)) {
					if (target == compiler) {
						workspaceIndex.remove(moduleName);
						documentationIndex.remove(moduleName);
						structuralIndex.remove(moduleName);
					}
					changed++;
				}
			}
		return changed;
	}

	static function normalizeScope(scope:Null<Array<String>>):Null<Array<String>> {
		if (scope == null)
			return null;
		var normalized = [for (root in scope) comparablePhysicalPath(root)];
		normalized.sort(Reflect.compare);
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

	public function compile(entryModule:String, ?token:CancellationToken):CompileResult
		return compiler.compile(entryModule, token);

	public function analyze(entryModule:String, ?token:CancellationToken,
			?roots:Array<String>):compiler.Compiler.AnalysisResult {
		lastAnalysisBodyOnly = false;
		var previousSemantic = compiler.state.semanticProgram;
		try {
			if (PeakProbe.on())
				PeakProbe.mark("lsp-analyze-start", entryModule + " loaded=" + Lambda.count(compiler.modules));
			var indexedBodies:Null<Map<String, Bool>> = null;
			if (analysisOnly) {
				indexedBodies = [entryModule => true];
				if (roots != null)
					for (root in roots)
						indexedBodies.set(root, true);
			}
			var result = if (roots != null && indexedBodies != null)
				compiler.analyze(entryModule, token, {
					roots: roots,
					tolerateUnresolved: analysisOnly,
					indexedBodyModules: indexedBodies
				})
				else if (roots != null)
				compiler.analyze(entryModule, token, {
					roots: roots,
					tolerateUnresolved: analysisOnly
				})
				else if (indexedBodies != null)
				compiler.analyze(entryModule, token, {
					tolerateUnresolved: analysisOnly,
					indexedBodyModules: indexedBodies
				})
				else compiler.analyze(entryModule, token, {
					tolerateUnresolved: analysisOnly
				});
			lastAnalysisBodyOnly = previousSemantic != null && compiler.state.semanticProgram == previousSemantic;
			// The closure typed whole with it (the workspace's own modules, not package code) has its diagnostics too: a
			// dependent queued for diagnostics after an edit is usually in it, and analysing each again cost 2-3 s apiece.
			if (roots == null || roots.length == 0) {
				recordAnalysisOutcome(entryModule, Succeeded);
				for (name in result.moduleNames) {
					var state = compiler.modules.get(name);
					if (state != null && !state.packageCode)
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
			throw cancelled;
		} catch (error:CompileError) {
			// The entry's diagnostics are what its own failed analysis found: analysing it again at the same inputRevision
			// fails the same way. The rest of its closure is not marked: a failure can stop before typing a module,
			// which would keep errors of its own unreported.
			if (roots == null || roots.length == 0)
				recordAnalysisOutcome(entryModule, Failed(error.diagnostic.format()));
			if (PeakProbe.on())
				PeakProbe.mark("lsp-analyze-failed", entryModule);
			recoverCurrentSyntax(entryModule);
			PeakProbe.mark("lsp-recover-done");
			throw error;
		} catch (error:Dynamic) {
			var message = Std.string(error);
			if ((roots == null || roots.length == 0) && message == "Stack overflow")
				recordAnalysisOutcome(entryModule, Failed(message));
			throw error;
		}
	}

	function invalidateWorkspaceIndex():Void {
		workspaceIndexComplete = false;
		workspaceIndexScanActive = false;
		workspaceIndexOrder = [];
		workspaceIndexCoverage = [];
		workspaceIndexCursor = 0;
	}

	/**
	 * After a failed analysis of `entryModule`, a module of it left without a current syntax tree is parsed with recovery and
	 * indexed from its syntax, unless the failed typing already left it the real typer's index of the bodies that typed
	 * (`AnalysisTransaction`). The modules of it are the ones the analysis reached (`attempted`) and the ones the entry reaches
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
		if (StringTools.endsWith(path, ".*")) {
			var prefix = path.substr(0, path.length - 1),
				base = path.substr(0, path.length - 2),
				direct = compiler.modules.get(base);
			if (direct != null)
				return [direct];
			var dot = base.lastIndexOf(".");
			if (dot > 0) {
				var owner = compiler.modules.get(base.substr(0, dot));
				if (owner != null)
					return [owner];
			}
			return [
				for (name => state in compiler.modules)
					if (StringTools.startsWith(name, prefix) && name.indexOf(".", prefix.length) < 0) state
			];
		}
		var candidate = path;
		while (candidate.length > 0) {
			var found = compiler.modules.get(candidate);
			if (found != null)
				return [found];
			var dot = candidate.lastIndexOf(".");
			if (dot <= 0)
				break;
			candidate = candidate.substr(0, dot);
		}
		return [];
	}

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
			state.recoveredSemanticModel.index.indexRecoveredSyntax(recovered.program);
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
			?token:CancellationToken):compiler.Compiler.ValidationResult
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
	 * does; null for none.
	 */
	var documentedPackage:Null<String> = null;

	/**
	 * E1032 for each undocumented declaration of `state`'s API, when it is a module of the package that requires its
	 * documentation and its typed program is current: from a description of that one module (`DocumentationCoverage`).
	 */
	function missingDocumentation(state:ModuleState):Array<Diagnostic> {
		var semantic = compiler.state.semanticProgram, documented = documentedPackage;
		if (documented == null || semantic == null
			|| [for (diagnostic in state.diagnostics) if (diagnostic.severity == Error) diagnostic].length > 0)
			return [];
		var packages = new compiler.SourcePackages(compiler.options.sourcePackages);
		if (packages.packageOf(state.source.physicalPath) != documented)
			return [];
		var model = ApiModelBuilder.build(semantic, compiler.modules, [], [state.name], packages);
		return [
			for (diagnostic in DocumentationCoverage.missing(model))
				if (diagnostic.span.file.origin == state.source) diagnostic
		];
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

	public function codeActions(path:String, start:Int, end:Int):Array<CodeAction> {
		var state = stateFor(path), result:Array<CodeAction> = [];
		if (state == null)
			return result;
		for (diagnostic in shown(state)) {
			if (diagnostic.span.end < start || diagnostic.span.start > end)
				continue;
			for (fix in diagnostic.fixes)
				result.push({
					id: diagnostic.code + ":" + fix.id,
					title: fix.title,
					diagnostic: diagnostic,
					preferred: true,
					edits: [for (edit in fix.edits)
						{
							path: edit.span.file.path,
							span: edit.span,
							replacement: edit.replacement,
							revision: state.revision,
							stale: false
						}]
				});
			if (diagnostic.importCandidates.length == 0)
				continue;
			var file = diagnostic.span.file,
				tokens = try ImportOrder.tokens(file.path, file.text) catch (_:CompileError) null;
			if (tokens != null)
				for (candidate in diagnostic.importCandidates) {
					var insertion = ImportOrder.insertion(file.text, tokens, candidate);
					result.push({
						id: diagnostic.code + ":import:" + candidate,
						title: 'Import $candidate',
						diagnostic: diagnostic,
						preferred: diagnostic.importCandidates.length == 1,
						edits: [
							{
								path: file.path,
								span: new SourceSpan(file, insertion.offset, insertion.offset),
								replacement: insertion.text,
								revision: state.revision,
								stale: false
							}
						]
					});
				}
		}
		return result;
	}

	public function workspaceSymbols(query:String, ?token:CancellationToken):Array<WorkspaceSymbol> {
		var normalized = query.toLowerCase(),
			result:Array<WorkspaceSymbol> = [];
		for (state in compiler.modules) {
			if (token != null)
				token.check();
			if (ModuleReachability.isPlaceholder(state))
				continue;
			for (symbol in indexedWorkspaceSymbols(state))
				if (normalized.length == 0 || symbol.name.toLowerCase().indexOf(normalized) >= 0)
					result.push(symbol);
		}
		workspaceIndexComplete = true;
		workspaceIndexScanActive = false;
		workspaceIndexOrder = [];
		workspaceIndexCoverage = [];
		workspaceIndexCursor = 0;
		result.sort((left, right) -> {
			var leftPrefix = StringTools.startsWith(left.name.toLowerCase(), normalized),
				rightPrefix = StringTools.startsWith(right.name.toLowerCase(), normalized);
			if (leftPrefix != rightPrefix)
				return leftPrefix ? -1 : 1;
			var name = Reflect.compare(left.name, right.name);
			return name == 0 ? Reflect.compare(left.identity, right.identity) : name;
		});
		return result.length > 200 ? result.slice(0, 200) : result;
	}

	/** Index a bounded number of workspace files for low-priority editor queries. */
	public function indexWorkspaceSymbolsChunk(limit:Int, ?token:CancellationToken):Bool {
		if (workspaceIndexComplete && !workspaceIndexScanActive)
			return false;
		if (limit < 1)
			return true;
		if (!workspaceIndexScanActive) {
			workspaceIndexOrder =
				[for (name => state in compiler.modules) if (!ModuleReachability.isPlaceholder(state)) name];
			workspaceIndexOrder.sort(Reflect.compare);
			workspaceIndexCoverage = [for (name in workspaceIndexOrder) name => true];
			workspaceIndexCursor = 0;
			workspaceIndexScanActive = true;
		}
		var indexed = 0;
		while (workspaceIndexCursor < workspaceIndexOrder.length && indexed < limit) {
			if (token != null)
				token.check();
			var name = workspaceIndexOrder[workspaceIndexCursor++],
				state = compiler.modules.get(name);
			if (state == null)
				continue;
			var cached = workspaceIndex.get(name);
			if (cached == null || cached.revision != state.revision) {
				indexedWorkspaceSymbols(state);
				indexed++;
			}
		}
		if (workspaceIndexCursor >= workspaceIndexOrder.length) {
			workspaceIndexComplete = true;
			workspaceIndexScanActive = false;
			workspaceIndexOrder = [];
			workspaceIndexCoverage = [];
			workspaceIndexCursor = 0;
			return false;
		}
		return true;
	}

	public function workspaceSymbolsIndexNeedsWork():Bool
		return !workspaceIndexComplete || workspaceIndexScanActive;

	/** Return only indexed workspace candidates; never parse files on a completion request. */
	public function cachedWorkspaceSymbols(query:String, ?token:CancellationToken):WorkspaceCompletionIndex {
		var normalized = query.toLowerCase(),
			result:Array<WorkspaceSymbol> = [],
			incomplete = !workspaceIndexComplete;
		for (state in compiler.modules) {
			if (token != null)
				token.check();
			if (ModuleReachability.isPlaceholder(state))
				continue;
			var cached = workspaceIndex.get(state.name);
			if (cached == null || cached.revision != state.revision) {
				incomplete = true;
				continue;
			}
			for (symbol in cached.symbols)
				if (normalized.length == 0 || symbol.name.toLowerCase().indexOf(normalized) >= 0)
					result.push(symbol);
		}
		result.sort((left, right) -> {
			var leftPrefix = StringTools.startsWith(left.name.toLowerCase(), normalized),
				rightPrefix = StringTools.startsWith(right.name.toLowerCase(), normalized);
			if (leftPrefix != rightPrefix)
				return leftPrefix ? -1 : 1;
			var name = Reflect.compare(left.name, right.name);
			return name == 0 ? Reflect.compare(left.identity, right.identity) : name;
		});
		if (result.length > 200) {
			result.truncate(200);
			incomplete = true;
		}
		return {symbols: result, isIncomplete: incomplete};
	}

	public function resolveWorkspaceSymbol(identity:String, revision:Int):Null<WorkspaceSymbol> {
		for (state in compiler.modules)
			if (state.revision == revision && !ModuleReachability.isPlaceholder(state))
				for (symbol in indexedWorkspaceSymbols(state))
					if (symbol.identity == identity)
						return symbol;
		return null;
	}

	public function inlayHints(path:String, start:Int, end:Int, ?token:CancellationToken):Array<InlayHint> {
		var state = stateFor(path),
			result:Array<InlayHint> = [];
		if (state == null)
			return result;
		state = ensureBodiesIndexed(state, token);
		var model = effectiveSemanticModel(state),
			tokens = effectiveTokens(state);
		if (model == null || tokens == null)
			return result;
		for (index in 0...tokens.length) {
			if (token != null)
				token.check();
			var current = TokenId.ofRow(index);
			if (tokens.start(current) > end)
				break;
			if (tokens.kind(current) == Var && index + 1 < tokens.length
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier) {
				var name = TokenId.ofRow(index + 1),
					typed = index + 2 < tokens.length && tokens.kind(TokenId.ofRow(index + 2)) == Colon;
				if (tokens.end(name) >= start && tokens.end(name) <= end && !typed) {
					var context = model.index.completionContext(tokens.end(name)),
						localType:Null<CompilerType> = null;
					for (local in context.locals)
						if (local.name == tokens.text(name))
							localType = local.type;
					if (localType != null)
						result.push({
							position: tokens.end(name),
							label: ": " + compilerTypeName(localType),
							kind: "type",
							paddingLeft: false,
							paddingRight: false
						});
				}
			}
			if (tokens.kind(current) == LeftParen && index > 0
				&& (tokens.kind(TokenId.ofRow(index - 1)) == Identifier
				|| tokens.kind(TokenId.ofRow(index - 1)) == New))
				addParameterHints(path, tokens, index, start, end, result);
		}
		result.sort((left, right) -> Reflect.compare(left.position, right.position));
		return result;
	}

	public function prepareCallHierarchy(path:String, position:Int):Null<CallHierarchyItem> {
		var context = semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		return callHierarchyItem(context.symbol);
	}

	public function incomingCalls(identity:String, revision:Int, ?token:CancellationToken):Array<CallHierarchyRelation>
		return hierarchyCalls(identity, revision, true, token);

	public function outgoingCalls(identity:String, revision:Int, ?token:CancellationToken):Array<CallHierarchyRelation>
		return hierarchyCalls(identity, revision, false, token);

	public function isCallHierarchyCurrent(identity:String, revision:Int):Bool {
		var item = callHierarchyItem(cast identity);
		return item != null && item.revision == revision;
	}

	public function prepareTypeHierarchy(path:String, position:Int):Null<TypeHierarchyItem> {
		var context = semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		return typeHierarchyItem(context.symbol);
	}

	public function typeSupertypes(identity:String, revision:Int, ?token:CancellationToken):Array<TypeHierarchyItem>
		return hierarchyTypes(identity, revision, true, token);

	public function typeSubtypes(identity:String, revision:Int, ?token:CancellationToken):Array<TypeHierarchyItem>
		return hierarchyTypes(identity, revision, false, token);

	public function isTypeHierarchyCurrent(identity:String, revision:Int):Bool {
		var item = typeHierarchyItem(cast identity);
		return item != null && item.revision == revision;
	}

	public function foldingRanges(path:String):Array<FoldingRegion> {
		var state = stateFor(path);
		return state == null ? [] : indexedStructure(state).folds.copy();
	}

	/** Edits that format `path` between byte offsets `start` and `end`, with `config` (the file's project setting, ProjectFormat). */
	public function format(path:String, start:Int, end:Int, config:FormatConfig):Array<TextEdit> {
		var state = stateFor(path);
		if (state == null || start < 0 || end < start || end > state.source.bytes.length)
			return [];
		var source = state.source.text,
			formatted = Formatter.format(source, config, state.source.stringOffsetForByteOffset(start),
				state.source.stringOffsetForByteOffset(end), path);
		if (formatted == null || formatted == source)
			return [];
		var prefix = 0, limit = Std.int(Math.min(source.length, formatted.length));
		while (prefix < limit && source.charCodeAt(prefix) == formatted.charCodeAt(prefix))
			prefix++;
		var sourceSuffix = source.length, formattedSuffix = formatted.length;
		while (sourceSuffix > prefix
			&& formattedSuffix > prefix
			&& source.charCodeAt(sourceSuffix - 1) == formatted.charCodeAt(formattedSuffix - 1)) {
			sourceSuffix--;
			formattedSuffix--;
		}
		return [
			{
				path: path,
				span: state.source.span(state.source.byteOffsetForStringOffset(prefix),
					state.source.byteOffsetForStringOffset(sourceSuffix)),
				replacement: formatted.substring(prefix, formattedSuffix),
				revision: state.revision,
				stale: false
			}
		];
	}

	public function selectionRanges(path:String, positions:Array<Int>):Array<Array<SourceSpan>> {
		var state = stateFor(path), result:Array<Array<SourceSpan>> = [];
		if (state == null)
			return result;
		var structure = indexedStructure(state),
			tokens = effectiveTokens(state);
		for (position in positions) {
			var spans:Array<SourceSpan> = [];
			if (tokens != null)
				for (token in tokens)
					if (tokens.kind(token) != Eof && position >= tokens.start(token) && position <= tokens.end(token)) {
						spans.push(tokens.span(token));
						break;
					}
			for (span in structure.containers)
				if (position >= span.start && position <= span.end)
					spans.push(span);
			spans.sort((left, right) -> Reflect.compare(left.end - left.start, right.end - right.start));
			var unique:Array<SourceSpan> = [];
			for (span in spans)
				if (unique.length == 0 || unique[unique.length - 1].start != span.start
					|| unique[unique.length - 1].end != span.end)
					unique.push(span);
			result.push(unique);
		}
		return result;
	}

	public function documentLinks(path:String, ?token:CancellationToken):Array<DocumentLink> {
		var state = stateFor(path),
			tokens = state == null ? null : effectiveTokens(state),
			result:Array<DocumentLink> = [];
		if (state == null || tokens == null)
			return result;
		var index = 0;
		while (index < tokens.length) {
			if (token != null)
				token.check();
			if (tokens.kind(TokenId.ofRow(index)) != Import) {
				index++;
				continue;
			}
			index++;
			if (index >= tokens.length || tokens.kind(TokenId.ofRow(index)) != Identifier)
				continue;
			var start = tokens.start(TokenId.ofRow(index)),
				end = tokens.end(TokenId.ofRow(index)),
				parts = [tokens.text(TokenId.ofRow(index))];
			index++;
			while (index + 1 < tokens.length && tokens.kind(TokenId.ofRow(index)) == Dot
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier) {
				parts.push(tokens.text(TokenId.ofRow(index + 1)));
				end = tokens.end(TokenId.ofRow(index + 1));
				index += 2;
			}
			var importPath = parts.join("."),
				target = importedModule(importPath);
			if (target != null)
				result.push({
					span: state.source.span(start, end),
					targetPath: target.source.path,
					tooltip: "Open " + importPath
				});
		}
		return result;
	}

	function workspaceSymbolIdentity(identity:String):Null<WorkspaceSymbol> {
		for (state in compiler.modules)
			if (!ModuleReachability.isPlaceholder(state))
				for (symbol in indexedWorkspaceSymbols(state))
					if (symbol.identity == identity)
						return symbol;
		return null;
	}

	function importedModule(importPath:String):Null<ModuleState> {
		var candidate = importPath;
		while (candidate.length > 0) {
			var state = compiler.modules.get(candidate);
			if (state != null)
				return state;
			var separator = candidate.lastIndexOf(".");
			if (separator < 0)
				break;
			candidate = candidate.substring(0, separator);
		}
		return null;
	}

	function callHierarchyItem(identity:SemanticSymbolId):Null<CallHierarchyItem> {
		var resolved = compiler.semanticWorkspace.indexedSymbol(identity);
		if (resolved == null)
			return null;
		var signature = compiler.semanticWorkspace.indexedSignature(identity),
			kind = switch resolved.symbol.kind {
				case DeclarationKind.Function: "function";
				case DeclarationKind.Class: "class";
				case DeclarationKind.Member if (signature != null): "method";
				default: return null;
			},
				documentation = documentationFor(resolved.state, resolved.symbol.declaration),
				detail = signature == null ? resolved.symbol.name : signature.label;
		if (documentation.markdown.length > 0)
			detail += " — " + documentation.markdown.split("\n")[0];
		return {
			identity: Std.string(identity),
			name: sourceName(resolved.symbol.name),
			kind: kind,
			detail: detail,
			path: resolved.state.source.path,
			span: resolved.symbol.declaration,
			revision: resolved.state.revision,
			documentation: documentation.markdown
		};
	}

	function hierarchyCalls(identity:String, revision:Int, incoming:Bool,
			?token:CancellationToken):Array<CallHierarchyRelation> {
		indexLeftOutBodies(token);
		var origin = callHierarchyItem(cast identity),
			grouped:Map<String, CallHierarchyRelation> = [];
		if (origin == null || origin.revision != revision)
			return [];
		for (located in compiler.semanticWorkspace.indexedCalls(token)) {
			var edge = located.edge,
				matches = incoming ? Std.string(edge.callee) == identity : Std.string(edge.caller) == identity;
			if (!matches)
				continue;
			var relatedId = incoming ? edge.caller : edge.callee,
				key = Std.string(relatedId),
				relation = grouped.get(key);
			if (relation == null) {
				var item = callHierarchyItem(relatedId);
				if (item == null)
					continue;
				grouped.set(key, relation = {item: item, ranges: []});
			}
			relation.ranges.push(edge.span);
		}
		var result = [for (relation in grouped) relation];
		result.sort((left, right) -> Reflect.compare(left.item.identity, right.item.identity));
		for (relation in result)
			relation.ranges.sort((left, right) -> Reflect.compare(left.start, right.start));
		return result;
	}

	function typeHierarchyItem(identity:SemanticSymbolId):Null<TypeHierarchyItem> {
		var resolved = compiler.semanticWorkspace.indexedSymbol(identity);
		if (resolved == null)
			return null;
		var kind = switch resolved.symbol.kind {
			case DeclarationKind.Class: "class";
			case DeclarationKind.Interface: "interface";
			default: return null;
		};
		return {
			identity: Std.string(identity),
			name: sourceName(resolved.symbol.name),
			kind: kind,
			detail: resolved.symbol.name,
			path: resolved.state.source.path,
			span: resolved.symbol.declaration,
			revision: resolved.state.revision
		};
	}

	function hierarchyTypes(identity:String, revision:Int, supertypes:Bool,
			?token:CancellationToken):Array<TypeHierarchyItem> {
		var origin = typeHierarchyItem(cast identity);
		if (origin == null || origin.revision != revision)
			return [];
		var identities = supertypes ? compiler.semanticWorkspace.directTypeSupertypes(cast identity,
			token) : compiler.semanticWorkspace.directTypeSubtypes(cast identity, token),
			result:Array<TypeHierarchyItem> = [];
		for (related in identities) {
			var item = typeHierarchyItem(related);
			if (item != null)
				result.push(item);
		}
		result.sort((left, right) -> {
			var name = Reflect.compare(left.name, right.name);
			return name == 0 ? Reflect.compare(left.identity, right.identity) : name;
		});
		return result;
	}

	/** Whether editor spans and typed data belong to the latest source revision. */
	public function isCurrent(path:String):Bool {
		var state = stateFor(path);
		return state != null && state.ast != null && state.lastGoodRevision == state.revision;
	}

	/** Current syntax facts remain safe for navigation when dependency typing fails. */
	public function hasCurrentSyntax(path:String):Bool {
		var state = stateFor(path),
			model = state == null ? null : effectiveSemanticModel(state);
		return state != null && model != null && model.revision == state.revision;
	}

	public function documentSymbols(path:String):Array<DocumentSymbol> {
		var state = stateFor(path),
			result:Array<DocumentSymbol> = [],
			ast = state == null ? null : effectiveAst(state);
		if (state == null || ast == null)
			return result;
		for (fn in ast.functions)
			result.push({
				name: fn.name,
				kind: "function",
				detail: '${fn.name}():${resultText(state, ast, null, fn)}',
				span: fn.span
			});
		for (alias in ast.aliases)
			result.push({
				name: alias.name,
				kind: "type",
				detail: 'typedef ${alias.name}${alias.typeParameters.length == 0 ? "" : "<" + alias.typeParameters.join(",") + ">"}=${typeName(alias.type)}',
				span: alias.span
			});
		for (interfaceDecl in ast.interfaces) {
			result.push({
				name: interfaceDecl.name,
				kind: "interface",
				detail: 'interface ${interfaceDecl.name}',
				span: interfaceDecl.span
			});
			for (method in interfaceDecl.methods)
				result.push({
					name: method.name,
					kind: "method",
					detail: '${method.name}():${typeName(method.result)}',
					span: method.span
				});
		}
		for (enumDecl in ast.enums) {
			result.push({
				name: enumDecl.name,
				kind: "enum",
				detail: 'enum ${enumDecl.name}',
				span: enumDecl.span
			});
			for (caseDecl in enumDecl.cases)
				result.push({
					name: caseDecl.name,
					kind: "enumCase",
					detail: '${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + typeName(param.type)].join(",")})',
					span: caseDecl.span
				});
		}
		for (classDecl in ast.classes) {
			result.push({
				name: classDecl.name,
				kind: classDecl.isStruct == true ? "struct" : "class",
				detail: '${classDecl.isStruct == true ? "struct" : "class"} ${classDecl.name}',
				span: classDecl.span
			});
			for (field in classDecl.fields)
				result.push({
					name: field.name,
					kind: "field",
					detail: '${field.name}:${fieldTypeText(state, ast, classDecl.name, field)}',
					span: field.span
				});
			for (method in classDecl.methods)
				result.push({
					name: method.name,
					kind: "method",
					detail: '${method.name}():${resultText(state, ast, classDecl.name, method)}',
					span: method.span
				});
		}
		result.sort((a, b) -> Reflect.compare(a.name, b.name));
		tagResults(result, state);
		return result;
	}

	public function complete(path:String, position:Int, ?token:CancellationToken):Array<CompletionItem>
		return completeResult(path, position, token).items;

	public function completeResult(path:String, position:Int, ?token:CancellationToken,
			?allowPartialWorkspaceIndex:Bool = false):CompletionResult {
		if (token != null)
			token.check();
		var state = stateFor(path),
			result:Array<CompletionItem> = [],
			seen:Map<String, Bool> = [],
			ast = state == null ? null : effectiveAst(state);
		if (state == null || ast == null)
			return completionResult(result);
		state = ensureBodiesIndexed(state, token, position);
		var prefix = identifierPrefix(state.source, position);
		var qualifier = memberQualifier(state.source, position),
			model = effectiveSemanticModel(state),
			semanticContext = model == null ? null : model.index.completionContext(position, qualifier);
		var workspaceIndexIncomplete = false;
		if (qualifier != null) {
			if (semanticContext != null && semanticContext.receiver != null)
				addInstanceMembers(semanticContext.receiver, prefix, result, seen);
			if (state.ast == null && state.recoveredAst != null) {
				var recoveredReceiver = recoveredQualifierType(state.recoveredAst, qualifier, position);
				if (recoveredReceiver != null)
					addInstanceMembers(recoveredReceiver, prefix, result, seen);
			}
			for (enumDecl in ast.enums)
				if (enumDecl.name == qualifier) {
					for (caseDecl in enumDecl.cases)
						if (prefix.length == 0 || StringTools.startsWith(caseDecl.name, prefix))
							addMember(caseDecl.name, "enumCase",
								'${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + typeName(param.type)].join(",")})',
								prefix, result, seen);
					// Its static methods, and its static variables, which its storage class keeps (`TypeStatics`).
					addEnumMembers(state, ast, enumDecl, true, prefix, result, seen);
					for (classDecl in ast.classes)
						if (classDecl.name == TypeStatics.storageName(enumDecl.name))
							addClassMembers(state, ast, classDecl, true, prefix, result, seen);
				}
			if (model != null)
				for (symbol in compiler.semanticWorkspace.visibleSymbols(state, token)) {
					var separator = symbol.name.lastIndexOf(".");
					if (symbol.kind == DeclarationKind.EnumCase
						&& separator > 0
						&& sourceName(symbol.name.substring(0, separator)) == qualifier)
						addMember(symbol.name.substring(separator + 1), "enumCase", symbol.name, prefix, result, seen);
				}
			if (semanticContext == null || semanticContext.receiver == null) {
				var owner = memberQualifier(state.source, position, true);
				for (entry in ast.imports)
					if ((entry.alias ?? sourceName(entry.path)) == owner) {
						owner = entry.path;
						break;
					}
				var directModule = compiler.modules.get(owner);
				if (directModule != null) {
					var declarations = effectiveAst(directModule);
					if (declarations != null)
						for (classDecl in declarations.classes)
							if ((directModule == state && classDecl.name == owner)
								|| ModuleCanonicalizer.typePath(directModule.name, declarations.packageName,
								classDecl.name, classDecl.visibility) == owner)
								addClassMembers(directModule, declarations, classDecl, true, prefix, result, seen);
				}
				if (result.length == 0)
					for (candidate in compiler.modules) {
						var declarations = effectiveAst(candidate);
						if (declarations != null)
							for (classDecl in declarations.classes)
								if ((candidate == state && classDecl.name == owner)
									|| ModuleCanonicalizer.typePath(candidate.name, declarations.packageName,
									classDecl.name, classDecl.visibility) == owner)
									addClassMembers(candidate, declarations, classDecl, true, prefix, result, seen);
					}
			}
			if (result.length > 0) {
				sortCompletion(result);
				tagResults(result, state);
				return completionResult(result);
			}
		}
		if (semanticContext != null)
			for (local in semanticContext.locals)
				if (prefix.length == 0 || StringTools.startsWith(local.name, prefix))
					addMember(local.name, "variable", local.name + ":" + compilerTypeName(local.type), prefix,
						result, seen, semanticContext.expected != null
						&& completionTypeCompatible(local.type, semanticContext.expected) ? 0 : 2);
		if (!isCurrent(path))
			addRecoveredLocals(ast, position, prefix, result, seen);
		if (semanticContext != null && semanticContext.expected != null)
			for (symbol in compiler.semanticWorkspace.enumCases(semanticContext.expected, token)) {
				var label = sourceName(symbol.name);
				if (prefix.length > 0 && !StringTools.startsWith(label, prefix))
					continue;
				var signature = compiler.semanticWorkspace.indexedSignature(symbol.id),
					insertText = signature != null && signature.parameters.length > 0 ? label + "(" : label;
				addMember(label, "enumCase", symbol.name, prefix, result, seen, 1, insertText);
			}
		if (model != null)
			for (symbol in compiler.semanticWorkspace.visibleSymbols(state, token))
				if (symbol.name.indexOf(".") < 0
					&& (prefix.length == 0 || StringTools.startsWith(symbol.name, prefix))) {
					var signature = compiler.semanticWorkspace.indexedSignature(symbol.id);
					addMember(symbol.name, completionDeclarationKind(symbol.kind), symbol.name, prefix, result, seen, 3,
						signature == null ? null : symbol.name + "(", Std.string(symbol.id));
				}
		if (qualifier == null && !allowPartialWorkspaceIndex)
			for (candidate in compiler.semanticWorkspace.importableSymbols(state, token)) {
				var symbol = candidate.symbol;
				if (prefix.length > 0 && !StringTools.startsWith(symbol.name, prefix))
					continue;
				var signature = compiler.semanticWorkspace.indexedSignature(symbol.id);
				addMember(symbol.name, completionDeclarationKind(symbol.kind), symbol.name, prefix, result, seen, 4,
					signature == null ? null : symbol.name + "(",
					Std.string(symbol.id), candidate.importPath);
			}
		if (qualifier == null) {
			var workspace:WorkspaceCompletionIndex;
			if (allowPartialWorkspaceIndex)
				workspace = cachedWorkspaceSymbols(prefix, token);
			else
				workspace = {symbols: workspaceSymbols(prefix, token), isIncomplete: false};
			var candidates = workspace.symbols, counts:Map<String, Int> = [];
			workspaceIndexIncomplete = workspace.isIncomplete;
			for (candidate in candidates)
				if (candidate.container == null && isImportableCompletionKind(candidate.kind))
					counts.set(candidate.name, (counts.exists(candidate.name) ? counts.get(candidate.name) : 0) + 1);
			for (candidate in candidates) {
				var module = ModulePath.fromFile(candidate.path);
				if (candidate.container == null
					&& isImportableCompletionKind(candidate.kind)
					&& (counts.get(candidate.name) == 1 || workspaceIndexIncomplete)
					&& module != state.name)
					addMember(candidate.name, candidate.kind, candidate.detail, prefix, result, seen, 4, null,
						"workspace|" + candidate.identity,
						workspaceIndexIncomplete ? null : module);
			}
		}
		addDocumentCompletionSymbols(state, ast, prefix, result, seen);
		sortCompletion(result);
		tagResults(result, state);
		return completionResult(result, workspaceIndexIncomplete);
	}

	public function resolveCompletion(path:String, identity:String, revision:Int,
			?importPath:String):Null<ResolvedCompletion> {
		var state = stateFor(path);
		if (state == null || state.revision != revision)
			return null;
		if (StringTools.startsWith(identity, "workspace|")) {
			var candidate = workspaceSymbolIdentity(identity.substring("workspace|".length));
			if (candidate == null)
				return null;
			var edits:Array<TextEdit> = [],
				edit = importPath == null ? null : importEdit(state, importPath);
			if (edit != null)
				edits.push(edit);
			return {
				detail: candidate.detail,
				documentation: candidate.documentation == null
					|| candidate.documentation.length == 0 ? "Declared in " + candidate.path : candidate.documentation,
				edits: edits
			};
		}
		var resolved = compiler.semanticWorkspace.indexedSymbol(cast identity);
		if (resolved == null)
			return null;
		var signature = compiler.semanticWorkspace.indexedSignature(cast identity),
			edits:Array<TextEdit> = [];
		if (importPath != null) {
			var edit = importEdit(state, importPath);
			if (edit != null)
				edits.push(edit);
		}
		var documentation = documentationFor(resolved.state, resolved.symbol.declaration);
		return {
			detail: signature == null ? resolved.symbol.name + ":" + Std.string(resolved.symbol.kind) : signature.label,
			documentation: documentation.markdown.length == 0
				? "Declared in " + resolved.state.source.path : documentation.markdown,
			edits: edits
		};
	}

	public function documentHighlights(path:String, position:Int, ?token:CancellationToken):Array<DocumentHighlight> {
		if (token != null)
			token.check();
		var context = semanticQuery(path, position),
			result:Array<DocumentHighlight> = [];
		if (context == null || context.symbol == null)
			return result;
		var declaration = context.model.index.symbol(context.symbol),
			source = context.state.source;
		for (span in context.model.index.locations(context.symbol)) {
			if (token != null)
				token.check();
			result.push({
				span: span,
				write: declaration != null && sameSpan(span, declaration.declaration)
					|| assignmentFollows(source, span.end)
			});
		}
		result.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		return result;
	}

	public function semanticTokens(path:String, ?token:CancellationToken):Array<SemanticToken> {
		var state = stateFor(path),
			result:Array<SemanticToken> = [];
		if (state == null)
			return result;
		state = ensureBodiesIndexed(state, token);
		var tokens = effectiveTokens(state),
			model = effectiveSemanticModel(state);
		var semanticTypes:Map<String, String> = [];
		if (tokens == null)
			return result;
		for (index in 0...tokens.length) {
			var lexical = TokenId.ofRow(index);
			if (token != null)
				token.check();
			// The `=` of a `>=`, which is one operator with its `>`.
			if (tokens.kind(lexical) == Eof || index > 0 && tokens.startsGreaterEqual(TokenId.ofRow(index - 1)))
				continue;
			var type:Null<String> = switch tokens.kind(lexical) {
				case Identifier: var semantic = semanticTokenType(model, tokens.start(lexical),
					semanticTypes);
					semantic == "variable" && isParameterToken(tokens, index) ? "parameter" : semantic;
				case TypeInt, TypeBool, TypeFloat, TypeString, Void: "type";
				case Integer, Float: "number";
				case StringLiteral: "string";
				case LeftParen, RightParen, LeftBrace, RightBrace, Colon, Semicolon, Comma, Dot, Assign, PlusAssign,
					MinusAssign, Increment, Decrement, Plus,
					Minus, Arrow, Star, Slash, Percent, Less, Greater, LessEqual, GreaterEqual, EqualEqual, NotEqual,
					Not, BitNot, AndAnd, OrOr, Ampersand,
					Pipe, Caret, LeftBracket, RightBracket, Question, At: "operator";
				default: "keyword";
			};
			if (type != null) {
				var indexed = model == null ? null : model.index.symbolAt(tokens.start(lexical)), modifiers = [];
				if (indexed != null && semanticDeclaration(model, indexed.id, tokens.span(lexical))) {
					modifiers.push("declaration");
					if (documentationFor(state, indexed.declaration).deprecated)
						modifiers.push("deprecated");
					if (hasDeclarationModifier(tokens, index, Static))
						modifiers.push("static");
					if (hasDeclarationModifier(tokens, index, Final))
						modifiers.push("readonly");
				}
				var end = tokens.startsGreaterEqual(lexical)
					? tokens.end(TokenId.ofRow(index + 1)) : tokens.end(lexical);
				addSemanticSpan(state.source, tokens.start(lexical), end, type, modifiers, result);
			}
		}
		addCommentTokens(state.source, result);
		result.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		return result;
	}

	public function hover(path:String, position:Int):Null<String> {
		var state = stateFor(path),
			ast = state == null ? null : effectiveAst(state);
		if (state == null || ast == null)
			return null;
		state = ensureBodiesIndexed(state, null, position);
		var model = effectiveSemanticModel(state),
			indexedId = model == null ? null : model.index.symbolIdAt(position),
			described = indexedId == null ? null : apiEntry(indexedId);
		// A declaration is shown as the API reference shows it; a local, or an edit not yet analyzed, as the index has it.
		switch described {
			case TypeEntry(declaration):
				return ApiText.declaration(declaration);
			case MemberEntry(member, _):
				return ApiText.member(member);
			case null:
		}
		var indexedSignature = indexedId == null ? null : compiler.semanticWorkspace.indexedSignature(indexedId);
		if (indexedSignature != null)
			return indexedSignature.label;
		if (indexedId != null && model != null) {
			var indexed = model.index.symbol(indexedId),
				indexedType = model.index.typeAt(position);
			if (indexed != null && indexedType != null)
				return indexed.name + ":" + compilerTypeName(indexedType);
		}
		var name = identifierPrefix(state.source, position);
		if (name.length == 0)
			return null;
		var qualifier = memberQualifier(state.source, position);
		if (qualifier != null) {
			for (enumDecl in ast.enums)
				if (enumDecl.name == qualifier)
					for (caseDecl in enumDecl.cases)
						if (caseDecl.name == name)
							return '${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + typeName(param.type)].join(",")})';
			for (classDecl in ast.classes)
				if (classDecl.name == qualifier)
					for (field in classDecl.fields)
						if (field.name == name && field.isStatic)
							return '${field.name}:${fieldTypeText(state, ast, classDecl.name, field)}';
			var model = effectiveSemanticModel(state),
				context = model == null ? null : model.index.completionContext(position, qualifier),
				members:Array<CompletionItem> = [];
			if (context != null && context.receiver != null) {
				var seen:Map<String, Bool> = [];
				addInstanceMembers(context.receiver, name, members, seen);
				if (members.length > 0)
					return members[0].detail;
			}
		}
		for (symbol in documentSymbols(path))
			if (symbol.name == name)
				return symbol.detail;
		return null;
	}

	public function hoverDocumentation(path:String, position:Int):Null<SymbolDocumentation> {
		var context = semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return null;
		var resolved = compiler.semanticWorkspace.indexedSymbol(context.symbol);
		if (resolved == null)
			return null;
		var documentation = documentationFor(resolved.state, resolved.symbol.declaration);
		if (documentation.lines.length > 0)
			return documentation;
		// A member without a comment of its own is documented by the one it overrides or implements, as the reference shows.
		return switch apiEntry(context.symbol) {
			case MemberEntry(member, owner) if (member.overrides != null && owner != null && apiBuilder != null):
				apiBuilder.inheritedDocumentation(owner, member.name) ?? documentation;
			case _:
				documentation;
		};
	}

	public function signatureHelp(path:String, position:Int):Null<SignatureHelp> {
		var state = stateFor(path);
		if (state == null)
			return null;
		state = ensureBodiesIndexed(state, null, position);
		var tokens = effectiveTokens(state),
			model = effectiveSemanticModel(state);
		if (tokens == null || model == null)
			return null;
		var open = callOpenToken(tokens, position);
		if (open < 1)
			return null;
		var callee = open - 1;
		// A call's type arguments sit between its callee and its parenthesis (`decode<User>(bytes)`).
		if (callee >= 0 && tokens.kind(TokenId.ofRow(callee)) == Greater) {
			var depth = 0;
			while (callee >= 0) {
				var kind = tokens.kind(TokenId.ofRow(callee));
				if (kind == Greater)
					depth++;
				else if (kind == Less && --depth == 0)
					break;
				callee--;
			}
		}
		while (callee >= 0 && tokens.kind(TokenId.ofRow(callee)) != Identifier)
			callee--;
		if (callee < 0)
			return null;
		var id = model.index.symbolIdAt(tokens.start(TokenId.ofRow(callee)) + 1),
			callable = id == null ? null : apiCallable(id),
			described:Null<compiler.semantic.SemanticIndex.SemanticSignatureInfo> = callable == null ? null : {
				label: ApiText.member(callable),
				parameters: [for (argument in callable.arguments ?? []) ApiText.argument(argument)],
				result: callable.result == null ? "" : ApiText.type(callable.result)
			},
			signature = described != null ? described : id == null
				? null : compiler.semanticWorkspace.indexedSignature(id);
		if (signature == null)
			return null;
		var active = activeCallParameter(tokens, open, position);
		if (signature.parameters.length > 0 && active >= signature.parameters.length)
			active = signature.parameters.length - 1;
		var result:SignatureHelp = {
			label: signature.label,
			parameters: signature.parameters,
			activeParameter: active
		};
		var resolved = compiler.semanticWorkspace.indexedSymbol(id),
			documentation = resolved == null ? null : documentationFor(resolved.state, resolved.symbol.declaration);
		if (documentation != null) {
			Reflect.setField(result, "documentation", documentation.markdown);
			Reflect.setField(result, "parameterDocumentation", [for (parameter in signature.parameters) {
				var separator = parameter.indexOf(":"),
					name = separator < 0 ? parameter : parameter.substring(0, separator);
				documentation.parameters.get(StringTools.startsWith(name, "?") ? name.substr(1) : name);
			}]);
		}
		tagResults([result], state);
		return result;
	}

	/**
	 * The API model's description of the declaration symbol `id` (`ApiModelBuilder`), from the semantic program the last
	 * analysis kept: a type, or a member of a type or of a module. Null for a local or a type parameter, or for a declaration
	 * that program does not have (one an edit added since), which the index then describes.
	 */
	function apiEntry(id:SemanticSymbolId):Null<ApiEntry> {
		var semantic = compiler.state.semanticProgram, resolved = compiler.semanticWorkspace.indexedSymbol(id);
		if (semantic == null || resolved == null)
			return null;
		if (apiBuilderProgram != semantic && apiBuilderDeclarations != semantic.declarations) {
			apiBuilder = ApiModelBuilder.of(semantic, compiler.modules);
			apiBuilderProgram = semantic;
			apiBuilderDeclarations = semantic.declarations;
		} else if (apiBuilderProgram != semantic) {
			apiBuilderProgram = semantic;
		}
		var builder = apiBuilder;
		if (builder == null)
			return null;
		var module = resolved.state.name,
			separator = module.lastIndexOf("."),
			packageName = separator < 0 ? null : module.substr(0, separator),
			moduleAst = effectiveAst(resolved.state),
			symbol = resolved.symbol;
		function typePath(local:String):String
			return moduleAst == null ? ModuleCanonicalizer.qualifiedTypeName(packageName, local)
				: ModuleCanonicalizer.declaredTypePath(module, moduleAst, local);
		return switch symbol.kind {
			case DeclarationKind.Class | DeclarationKind.Interface | DeclarationKind.Enum | DeclarationKind.Abstract
				| DeclarationKind.Alias:
				var declaration = builder.typeNamed(typePath(symbol.name));
				declaration == null ? null : TypeEntry(declaration);
			case DeclarationKind.Member | DeclarationKind.EnumCase:
				var dot = symbol.name.lastIndexOf("."),
					owner = dot < 0 ? null : builder.typeNamed(typePath(symbol.name.substr(0, dot))),
					name = symbol.name.substr(dot + 1),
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

	static function callOpenToken(tokens:TokenTable, position:Int):Int {
		var depth = 0;
		var index = tokens.length - 1;
		while (index >= 0 && tokens.start(TokenId.ofRow(index)) >= position)
			index--;
		while (index >= 0) {
			switch tokens.kind(TokenId.ofRow(index)) {
				case RightParen:
					depth++;
				case LeftParen:
					if (depth == 0)
						return index;
					depth--;
				default:
			}
			index--;
		}
		return -1;
	}

	static function activeCallParameter(tokens:TokenTable, open:Int, position:Int):Int {
		var depth = 0, active = 0;
		for (index in open + 1...tokens.length) {
			var token = TokenId.ofRow(index);
			if (tokens.start(token) >= position)
				break;
			switch tokens.kind(token) {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					if (depth > 0)
						depth--;
				case Comma:
					if (depth == 0)
						active++;
				default:
			}
		}
		return active;
	}

	public function definition(path:String, position:Int):Null<SymbolLocation> {
		return indexedDefinition(path, position);
	}

	/**
		Syntax-backed definition fallback for a name on an `import` or `using` line at byte offset `position`,
		resolved against the compiler's loaded/stdlib modules and their parsed ASTs.
	**/
	public function importDefinition(path:String, position:Int):Null<SymbolLocation> {
		var resolved = resolveImportTarget(path, position);
		return resolved == null ? null : resolved.location;
	}

	/**
		Syntax-backed hover fallback for a name on an `import` or `using` line at byte offset `position`,
		resolved against the compiler's loaded/stdlib modules and their parsed ASTs.
	**/
	public function importHover(path:String, position:Int):Null<String> {
		var resolved = resolveImportTarget(path, position);
		return resolved == null ? null : resolved.detail;
	}

	function resolveImportTarget(path:String, position:Int):Null<{location:SymbolLocation, detail:String}> {
		var state = stateFor(path);
		if (state == null)
			return null;
		var tokens = effectiveTokens(state);
		if (tokens.length == 0) {
			try {
				var conditional = ConditionalCompilation.process(state.source, editorDefines);
				tokens = new Lexer(state.source, conditional.text).tokenizeTable();
			} catch (_:CompileError) {
				return null;
			}
		}
		var index = 0, segments:Null<Array<String>> = null, hit = -1;
		while (index < tokens.length) {
			var tok = TokenId.ofRow(index),
				kind = tokens.kind(tok);
			if (kind != Import && !(kind == Identifier && tokens.text(tok) == "using")) {
				index++;
				continue;
			}
			index++;
			if (index >= tokens.length || tokens.kind(TokenId.ofRow(index)) != Identifier)
				continue;
			var parts:Array<String> = [], matched = -1;
			while (index < tokens.length && tokens.kind(TokenId.ofRow(index)) == Identifier) {
				var partTok = TokenId.ofRow(index);
				if (position >= tokens.start(partTok) && position <= tokens.end(partTok))
					matched = parts.length;
				parts.push(tokens.text(partTok));
				index++;
				if (index + 1 < tokens.length && tokens.kind(TokenId.ofRow(index)) == Dot
					&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier)
					index++;
				else
					break;
			}
			// `import a.B as Alias` / `import a.B in Alias`: cursor on `Alias` navigates to `a.B`.
			if (index + 1 < tokens.length
				&& (tokens.kind(TokenId.ofRow(index)) == In
				|| (tokens.kind(TokenId.ofRow(index)) == Identifier && tokens.text(TokenId.ofRow(index)) == "as"))
				&& tokens.kind(TokenId.ofRow(index + 1)) == Identifier) {
				var aliasTok = TokenId.ofRow(index + 1);
				if (position >= tokens.start(aliasTok) && position <= tokens.end(aliasTok))
					matched = parts.length - 1;
				index += 2;
			}
			if (matched >= 0) {
				segments = parts;
				hit = matched;
				break;
			}
		}
		if (segments == null || hit < 0)
			return null;
		var parts = segments;
		function moduleFor(count:Int):Null<ModuleState> {
			if (count <= 0)
				return null;
			var name = parts.slice(0, count).join("."),
				loaded = compiler.modules.get(name);
			if (loaded != null)
				return ModuleReachability.isPlaceholder(loaded) ? null : loaded;
			return compiler.readModule(name);
		}
		var declaration = parts[hit],
			target = moduleFor(hit + 1),
			ownerType:Null<String> = null,
			allowTopLevel = true,
			allowMembers = false;
		if (target == null) {
			target = moduleFor(hit);
			if (target != null) {
				ownerType = sourceName(target.name);
				allowMembers = true;
			}
		}
		if (target == null && hit >= 2) {
			target = moduleFor(hit - 1);
			if (target != null) {
				ownerType = parts[hit - 1];
				allowTopLevel = false;
				allowMembers = true;
			}
		}
		if (target == null)
			return null;
		var found = findAstImportDeclaration(target, declaration, ownerType, allowTopLevel, allowMembers),
			span = found != null ? found.span : target.source.span(0, 0),
			detail = found != null ? found.detail : "module " + target.name,
			symbolName = found != null ? found.symbolName : declaration,
			origin = compiler.ffi.sourceOrigin(target.source.path, symbolName);
		var location:SymbolLocation = origin == null ? {
			path: target.source.path,
			span: span,
			revision: snapshotRevision(target),
			stale: false
		} : {
			path: origin.file.path,
			span: origin,
			revision: 0,
			stale: false
		};
		return {location: location, detail: detail};
	}

	function parsedAstFor(state:ModuleState):Null<compiler.syntax.Ast.AstProgram> {
		var ast = effectiveAst(state);
		if (ast != null)
			return ast;
		try {
			var conditional = ConditionalCompilation.process(state.source, editorDefines),
				tokens = new Lexer(state.source, conditional.text).tokenizeTable();
			return try new Parser(tokens).parseProgram() catch (_:CompileError) new Parser(tokens)
				.parseProgramRecovering()
				.program;
		} catch (_:CompileError) {
			return null;
		}
	}

	function findAstImportDeclaration(state:ModuleState, declaration:String, ownerType:Null<String>,
			allowTopLevel:Bool,
			allowMembers:Bool):Null<{
				span:SourceSpan,
				detail:String,
				symbolName:String
			}> {
		var ast = parsedAstFor(state);
		if (ast == null)
			return null;
		if (allowTopLevel) {
			for (decl in ast.classes)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: (decl.isStruct == true ? "struct " : "class ") + decl.name,
						symbolName: decl.name
					};
			for (decl in ast.interfaces)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: "interface " + decl.name,
						symbolName: decl.name
					};
			for (decl in ast.enums)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: "enum " + decl.name,
						symbolName: decl.name
					};
			for (decl in ast.abstracts)
				if (decl.name == declaration)
					return {
						span: decl.nameSpan ?? decl.span,
						detail: (decl.values == null ? "abstract " : "enum abstract ") + decl.name,
						symbolName: decl.name
					};
			for (alias in ast.aliases)
				if (alias.name == declaration)
					return {
						span: alias.nameSpan ?? alias.span,
						detail: 'typedef ${alias.name}=${typeName(alias.type)}',
						symbolName: alias.name
					};
			for (fn in ast.functions)
				if (fn.name == declaration)
					return {
						span: fn.nameSpan ?? fn.span,
						detail: '${fn.name}():${resultText(state, ast, null, fn)}',
						symbolName: fn.name
					};
			var moduleFields = ast.fields;
			if (moduleFields != null)
				for (field in moduleFields)
					if (field.name == declaration)
						return {
							span: field.nameSpan ?? field.span,
							detail: '${field.name}:${typeName(field.type)}',
							symbolName: field.name
						};
		}
		if (allowMembers) {
			for (decl in ast.classes)
				if (ownerType == null || decl.name == ownerType) {
					for (field in decl.fields)
						if (field.isStatic && field.name == declaration)
							return {
								span: field.nameSpan ?? field.span,
								detail: '${field.name}:${fieldTypeText(state, ast, decl.name, field)}',
								symbolName: decl.name + "." + field.name
							};
					for (method in decl.methods)
						if (method.isStatic && method.name == declaration)
							return {
								span: method.nameSpan ?? method.span,
								detail: methodDetail(state, ast, decl.name, method),
								symbolName: decl.name + "." + method.name
							};
				}
			for (decl in ast.enums)
				if (ownerType == null || decl.name == ownerType) {
					for (item in decl.cases)
						if (item.name == declaration)
							return {
								span: item.span,
								detail: decl.name + "." + item.name,
								symbolName: decl.name + "." + item.name
							};
					var enumFields = decl.fields;
					if (enumFields != null)
						for (field in enumFields)
							if (field.isStatic && field.name == declaration)
								return {
									span: field.nameSpan ?? field.span,
									detail: '${field.name}:${typeName(field.type)}',
									symbolName: decl.name + "." + field.name
								};
					var enumMethods = decl.methods;
					if (enumMethods != null)
						for (method in enumMethods)
							if (method.isStatic && !EnumConstants.isGetter(method.name) && method.name == declaration)
								return {
									span: method.nameSpan ?? method.span,
									detail: methodDetail(state, ast, decl.name, method),
									symbolName: decl.name + "." + method.name
								};
				}
			for (decl in ast.abstracts)
				if (ownerType == null || decl.name == ownerType) {
					var values = decl.values;
					if (values != null)
						for (value in values)
							if (value.name == declaration)
								return {
									span: value.span,
									detail: decl.name + "." + value.name,
									symbolName: decl.name + "." + value.name
								};
					for (field in decl.fields)
						if (field.isStatic && field.name == declaration)
							return {
								span: field.nameSpan ?? field.span,
								detail: '${field.name}:${typeName(field.type)}',
								symbolName: decl.name + "." + field.name
							};
					for (method in decl.methods)
						if (method.isStatic && method.name == declaration)
							return {
								span: method.nameSpan ?? method.span,
								detail: methodDetail(state, ast, decl.name, method),
								symbolName: decl.name + "." + method.name
							};
				}
		}
		return null;
	}

	public function typeDefinition(path:String, position:Int, ?token:CancellationToken):Null<SymbolLocation> {
		if (token != null)
			token.check();
		var context = semanticQuery(path, position);
		if (context == null)
			return null;
		var target:Null<SemanticSymbolId> = null,
			symbol = context.symbol == null ? null : compiler.semanticWorkspace.indexedSymbol(context.symbol);
		if (symbol != null && isTypeDeclaration(symbol.symbol.kind))
			target = symbol.symbol.id;
		else {
			var declaration = typeDeclaration(context.model.index.typeAt(position));
			if (declaration != null)
				target = isCurrent(path) ? compiler.semanticWorkspace.resolveTypeSymbolId(declaration)
					: recoveredTypeSymbol(context.model, declaration,
					symbol == null ? position : symbol.symbol.declaration.start);
		}
		if (target == null)
			return null;
		var resolved = compiler.semanticWorkspace.indexedSymbol(target);
		return resolved == null ? null : definitionLocation(resolved.state, resolved.symbol);
	}

	/** Resolve syntax-only type names in their declaring file; never guess between imports. */
	function recoveredTypeSymbol(model:SemanticModel, name:String, position:Int):Null<SemanticSymbolId> {
		var methods = model.program.functions.copy();
		for (owner in model.program.classes) {
			if (position >= owner.span.start && position <= owner.span.end && owner.typeParameters.indexOf(name) >= 0)
				return null;
			methods = methods.concat(owner.methods);
		}
		for (owner in model.program.abstracts) {
			if (position >= owner.span.start && position <= owner.span.end && owner.typeParameters.indexOf(name) >= 0)
				return null;
			methods = methods.concat(owner.methods);
		}
		for (owner in model.program.interfaces) {
			if (position >= owner.span.start && position <= owner.span.end && owner.typeParameters.indexOf(name) >= 0)
				return null;
			methods = methods.concat(owner.methods);
		}
		for (method in methods)
			if (position >= method.span.start && position <= method.span.end
				&& method.typeParameters.indexOf(name) >= 0)
				return null;
		if (name.indexOf(".") >= 0)
			return compiler.semanticWorkspace.resolveTypeSymbolId(name);
		for (symbol in model.index.symbols)
			if (symbol.name == name && isTypeDeclaration(symbol.kind))
				return symbol.id;
		var imports:Array<String> = [];
		for (entry in model.program.imports)
			if ((entry.alias == name || entry.alias == null && StringTools.endsWith(entry.path, "." + name))
				&& imports.indexOf(entry.path) < 0)
				imports.push(entry.path);
		if (imports.length > 0)
			return imports.length == 1 ? compiler.semanticWorkspace.resolveTypeSymbolId(imports[0]) : null;
		var prefix = model.program.packageName == null ? "" : Std.string(model.program.packageName) + ".";
		return compiler.semanticWorkspace.resolveTypeSymbolId(prefix + name);
	}

	public function implementations(path:String, position:Int, ?token:CancellationToken):Array<SymbolLocation> {
		indexLeftOutBodies(token);
		var context = semanticQuery(path, position);
		if (context == null || context.symbol == null)
			return [];
		return [for (implementation in compiler.semanticWorkspace.implementations(context.symbol, token))
			{
				path: implementation.span.file.path,
				span: implementation.span,
				revision: snapshotRevision(implementation.state),
				stale: snapshotRevision(implementation.state) != implementation.state.revision
			}];
	}

	static function typeDeclaration(type:Null<CompilerType>):Null<String>
		return switch type {
			case TNullable(element): typeDeclaration(element);
			case TAbstract(declaration, _, _), TInstance(_, declaration, _): declaration.name;
			default: null;
		};

	static function isTypeDeclaration(kind:DeclarationKind):Bool
		return kind == DeclarationKind.Alias || kind == DeclarationKind.Enum || kind == DeclarationKind.Abstract
			|| kind == DeclarationKind.Interface
			|| kind == DeclarationKind.Class;

	function indexedDefinition(path:String, position:Int):Null<SymbolLocation> {
		var context = semanticQuery(path, position);
		if (context == null)
			return null;
		var resolved = context.symbol == null ? null : compiler.semanticWorkspace.indexedSymbol(context.symbol);
		return resolved == null ? null : definitionLocation(resolved.state, resolved.symbol);
	}

	function definitionLocation(state:ModuleState,
			symbol:compiler.semantic.SemanticIndex.IndexedSemanticSymbol):SymbolLocation {
		var origin = compiler.ffi.sourceOrigin(symbol.declaration.file.path, symbol.name);
		return origin == null ? {
			path: symbol.declaration.file.path,
			span: symbol.declaration,
			revision: snapshotRevision(state),
			stale: snapshotRevision(state) != state.revision
		} : {
			path: origin.file.path,
			span: origin,
			revision: 0,
			stale: false
		};
	}

	public function references(path:String, position:Int, ?token:CancellationToken):Array<SymbolLocation> {
		var indexed = indexedReferences(path, position, token);
		return indexed == null ? [] : indexed;
	}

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
		if (!hydratingReleasedBodies && hasReleasedUnits(state)) {
			hydratingReleasedBodies = true;
			try {
				compiler.analyze(state.name, token, {
					tolerateUnresolved: analysisOnly,
					indexedBodyModules: [state.name => true]
				});
			} catch (cancelled:compiler.core.CancellationError) {
				hydratingReleasedBodies = false;
				throw cancelled;
			} catch (_:CompileError) {}
			hydratingReleasedBodies = false;
			state = compiler.modules.get(state.name) ?? state;
		}
		if (!analysisOnly)
			return state;
		var indexed = false;
		try {
			indexed = position != null ? indexModuleBodiesAt(state, position, token) : indexModuleBodies(state, token);
		} catch (error:haxe.Exception) {
			compiler.semanticWorkspace.invalidateResolutionCache();
			throw error;
		}
		if (indexed)
			compiler.semanticWorkspace.invalidateResolutionCache();
		return state;
	}

	/**
		Indexes only the unindexed typed body (plus its lambdas) whose span contains `position`.
		Avoids indexing 150+ untouched methods in a large file on a single-cursor hover/completion/definition.
	**/
	function indexModuleBodiesAt(state:ModuleState, position:Int, ?token:CancellationToken):Bool {
		var model = state.semanticModel;
		if (model == null || Maps.isEmpty(state.unindexedBodies))
			return false;
		var matched:Array<String> = [],
			matchedOrigins:Map<String, Bool> = [];
		for (name in state.unindexedBodies.keys()) {
			var fn = state.units.typed(name);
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
		for (name in state.unindexedBodies.keys()) {
			var fn = state.units.typed(name);
			if (fn != null && fn.origin != null && matchedOrigins.exists(fn.origin) && matched.indexOf(name) < 0)
				matched.push(name);
		}
		var indexed = false;
		for (name in matched) {
			if (token != null)
				token.check();
			var fn = state.units.typed(name);
			state.unindexedBodies.remove(name);
			if (fn != null) {
				indexed = true;
				model.index.indexTypedFunction(fn, compiler.semanticWorkspace.resolveSymbolId,
					compiler.semanticWorkspace.resolveEnumCaseId);
			}
		}
		return indexed;
	}

	/**
		Indexes the typed bodies analyses left out (`AnalysisRequest.indexedBodyModules`), for a query that reads every
		module's index: references, rename, implementations and the call hierarchy. The first such query pays what each
		analysis saved.
	**/
	function indexLeftOutBodies(?token:CancellationToken):Void {
		if (!hydratingReleasedBodies) {
			var releasedModules:Array<String> = [];
			for (state in compiler.modules) {
				if (token != null)
					token.check();
				if (!state.source.isStandardLibrarySource && !ModuleReachability.isPlaceholder(state)
					&& hasReleasedUnits(state))
					releasedModules.push(state.name);
			}
			if (releasedModules.length > 0) {
				releasedModules.sort(Reflect.compare);
				hydratingReleasedBodies = true;
				try {
					compiler.analyze(releasedModules[0], token, {
						roots: releasedModules,
						tolerateUnresolved: analysisOnly,
						indexedBodyModules: [for (name in releasedModules) name => true]
					});
				} catch (cancelled:compiler.core.CancellationError) {
					hydratingReleasedBodies = false;
					throw cancelled;
				} catch (_:CompileError) {}
				hydratingReleasedBodies = false;
			}
		}
		var indexed = false;
		try {
			for (state in compiler.modules) {
				if (token != null)
					token.check();
				if (indexModuleBodies(state, token))
					indexed = true;
			}
		} catch (error:haxe.Exception) {
			compiler.semanticWorkspace.invalidateResolutionCache();
			throw error;
		}
		if (indexed)
			compiler.semanticWorkspace.invalidateResolutionCache();
		if (token != null)
			token.check();
	}

	/**
		Indexes the bodies `state`'s analysis left out, checking `token` between functions so no function is ever
		half-indexed, and returns whether any body was indexed.
	**/
	function indexModuleBodies(state:ModuleState, ?token:CancellationToken):Bool {
		var model = state.semanticModel;
		if (model == null || Maps.isEmpty(state.unindexedBodies))
			return false;
		var indexed = false;
		for (name in [for (name in state.unindexedBodies.keys()) name]) {
			if (token != null)
				token.check();
			var fn = state.units.typed(name);
			state.unindexedBodies.remove(name);
			if (fn != null) {
				indexed = true;
				model.index.indexTypedFunction(fn, compiler.semanticWorkspace.resolveSymbolId,
					compiler.semanticWorkspace.resolveEnumCaseId);
			}
		}
		return indexed;
	}

	function indexedReferences(path:String, position:Int, ?token:CancellationToken):Null<Array<SymbolLocation>> {
		indexLeftOutBodies(token);
		var context = semanticQuery(path, position);
		if (context == null)
			return null;
		var id = context.symbol;
		if (id == null)
			return null;
		var result:Array<SymbolLocation> = [for (location in compiler.semanticWorkspace.indexedLocations(id, token))
			{
				path: location.span.file.path,
				span: location.span,
				revision: snapshotRevision(location.state),
				stale: snapshotRevision(location.state) != location.state.revision
			}];
		result.sort((left, right) -> {
			var path = Reflect.compare(left.path, right.path);
			return path == 0 ? Reflect.compare(left.span.start, right.span.start) : path;
		});
		return result.length > MAX_REFERENCE_RESULTS ? result.slice(0, MAX_REFERENCE_RESULTS) : result;
	}

	public function rename(path:String, position:Int, replacement:String, ?token:CancellationToken):Array<TextEdit> {
		indexLeftOutBodies(token);
		var context = semanticQuery(path, position),
			indexedId = context == null ? null : context.symbol,
			name = symbolAt(path, position),
			result:Array<TextEdit> = [];
		if (indexedId == null || name == null || !isIdentifier(replacement) || replacement == name)
			return result;
		var targetReferences = references(path, position, token);
		if (indexedRenameCollides(indexedId, replacement, targetReferences))
			return result;
		for (reference in targetReferences)
			result.push({
				path: reference.path,
				span: reference.span,
				replacement: replacement,
				revision: reference.revision,
				stale: reference.stale
			});
		return result;
	}

	function indexedRenameCollides(target:SemanticSymbolId, replacement:String, affected:Array<SymbolLocation>):Bool {
		var affectedPaths:Map<String, Bool> = [];
		for (location in affected)
			affectedPaths.set(location.path, true);
		for (state in compiler.modules) {
			if (!affectedPaths.exists(state.source.path))
				continue;
			var tokens = effectiveTokens(state),
				model = effectiveSemanticModel(state);
			if (tokens != null && model != null)
				for (token in tokens)
					if (tokens.kind(token) == Identifier && tokens.text(token) == replacement) {
						var existing = model.index.symbolIdAt(tokens.start(token) + 1);
						if (existing != null && Std.string(existing) != Std.string(target)
							&& semanticNamesCollide(target, existing))
							return true;
					}
		}
		return false;
	}

	function semanticNamesCollide(left:SemanticSymbolId, right:SemanticSymbolId):Bool {
		var leftSymbol = compiler.semanticWorkspace.indexedSymbol(left),
			rightSymbol = compiler.semanticWorkspace.indexedSymbol(right);
		if (leftSymbol == null || rightSymbol == null)
			return false;
		var leftLocal = localCollisionScope(left),
			rightLocal = localCollisionScope(right);
		if (leftLocal != null || rightLocal != null)
			return leftLocal != null && leftLocal == rightLocal;
		if (leftSymbol.symbol.kind == DeclarationKind.Member && rightSymbol.symbol.kind == DeclarationKind.Member)
			return declarationOwner(leftSymbol.symbol.name) == declarationOwner(rightSymbol.symbol.name);
		return leftSymbol.state.name == rightSymbol.state.name;
	}

	static function localCollisionScope(id:SemanticSymbolId):Null<String> {
		var value = Std.string(id), marker = value.indexOf(":local:");
		if (marker < 0)
			return null;
		var identity = value.indexOf(":$" + "l", marker + 7);
		return identity < 0 ? value : value.substring(0, identity);
	}

	static function declarationOwner(name:String):String {
		var separator = name.lastIndexOf(".");
		return separator < 0 ? name : name.substring(0, separator);
	}

	function symbolAt(path:String, position:Int):Null<String> {
		var state = stateFor(path);
		var tokens = state == null ? null : effectiveTokens(state);
		if (state == null || tokens == null)
			return null;
		for (token in tokens)
			if (tokens.kind(token) == Identifier && position >= tokens.start(token) && position <= tokens.end(token))
				return tokens.text(token);
		return null;
	}

	static function isIdentifier(value:String):Bool {
		if (value.length == 0 || !isIdentifierStart(value.charCodeAt(0)))
			return false;
		for (i in 1...value.length)
			if (!isIdentifierPart(value.charCodeAt(i)))
				return false;
		return true;
	}

	function semanticQuery(path:String, position:Int, ?qualifier:String):Null<SemanticQueryContext> {
		var state = stateFor(path);
		if (state == null)
			return null;
		state = ensureBodiesIndexed(state, null, position);
		var model = effectiveSemanticModel(state);
		return model == null ? null : {
			state: state,
			model: model,
			symbol: model.index.symbolIdAt(position),
			completion: model.index.completionContext(position, qualifier),
			stale: snapshotRevision(state) != state.revision
		};
	}

	static function sourceName(name:String):String {
		var separator = name.lastIndexOf(".");
		return separator < 0 ? name : name.substring(separator + 1);
	}

	static function completionDeclarationKind(kind:DeclarationKind):String
		return switch kind {
			case DeclarationKind.Alias: "type";
			case DeclarationKind.EnumCase: "enumCase";
			default: Std.string(kind);
		};

	static function isImportableCompletionKind(kind:String):Bool
		return kind == "type" || kind == "abstract" || kind == "class" || kind == "interface" || kind == "enum"
			|| kind == "function";

	function addInstanceMembers(type:CompilerType, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		switch type {
			case TNullable(element):
				addInstanceMembers(element, prefix, result, seen);
			case TInstance(Class, declaration, _):
				var name = declaration.name,
					found = false;
				function inspectClassState(state:ModuleState):Void {
					var ast = effectiveAst(state);
					if (ast != null)
						for (classDecl in ast.classes)
							if (classDecl.name == name
								|| ModuleCanonicalizer.typePath(state.name, ast.packageName, classDecl.name,
								classDecl.visibility) == name) {
								found = true;
								addClassMembers(state, ast, classDecl, false, prefix, result, seen);
								if (classDecl.base != null)
									addInstanceMembers(TInstance(Class,
										DeclarationId.of(ModuleCanonicalizer.astTypeName(classDecl.base)),
										[]), prefix, result, seen);
							}
				}
				var direct = compiler.modules.get(name);
				if (direct != null)
					inspectClassState(direct);
				if (!found) {
					var dot = name.lastIndexOf(".");
					if (dot > 0) {
						var parentMod = compiler.modules.get(name.substr(0, dot));
						if (parentMod != null && parentMod != direct)
							inspectClassState(parentMod);
					}
				}
				if (!found)
					for (state in compiler.modules)
						inspectClassState(state);
			case TInstance(Interface, declaration, []):
				var name = declaration.name,
					found = false;
				function inspectInterfaceState(state:ModuleState):Void {
					var ast = effectiveAst(state);
					if (ast != null)
						for (interfaceDecl in ast.interfaces)
							if (interfaceDecl.name == name
								|| ModuleCanonicalizer.typePath(state.name, ast.packageName, interfaceDecl.name,
								interfaceDecl.visibility) == name) {
								found = true;
								for (method in interfaceDecl.methods)
									addMember(method.name, "method",
										'${method.name}(${[for (argument in method.arguments) typeName(argument.type)].join(",")}):${typeName(method.result)}',
										prefix, result, seen);
							}
				}
				var direct = compiler.modules.get(name);
				if (direct != null)
					inspectInterfaceState(direct);
				if (!found)
					for (state in compiler.modules)
						inspectInterfaceState(state);
			case TInstance(Enum, declaration, _):
				var name = declaration.name,
					found = false;
				// A value of an enum: its per-case constants and instance methods (docs/design/ENUM_MEMBERS.md).
				function inspectEnumState(state:ModuleState):Void {
					var ast = effectiveAst(state);
					if (ast != null)
						for (enumDecl in ast.enums)
							if (enumDecl.name == name
								|| ModuleCanonicalizer.typePath(state.name, ast.packageName, enumDecl.name,
								enumDecl.visibility) == name) {
								found = true;
								addEnumMembers(state, ast, enumDecl, false, prefix, result, seen);
							}
				}
				var direct = compiler.modules.get(name);
				if (direct != null)
					inspectEnumState(direct);
				if (!found)
					for (state in compiler.modules)
						inspectEnumState(state);
			case TArray(_):
				addMember("length", "field", "length:Int", prefix, result, seen);
				addBuiltinMethods(StdlibNames.ARRAY_METHODS, type, prefix, result, seen);
			case TMap(_, _):
				addBuiltinMethods(StdlibNames.MAP_METHODS, type, prefix, result, seen);
			case TString:
				addMember("length", "field", "length:Int", prefix, result, seen);
				addBuiltinMethods(StdlibNames.STRING_METHODS, type, prefix, result, seen);
			default:
		}
	}

	/**
	 * The methods of `receiver`, a built-in type, from the module declaring them (ADR 0020): each function, written without
	 * the receiver it takes first, its type parameters as the receiver binds them (`push(Int):Int` on an `Array<Int>`).
	 */
	function addBuiltinMethods(module:String, receiver:CompilerType, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		var state = compiler.readModule(module);
		if (state == null)
			return;
		// A module no build has parsed is parsed here for its declarations only; the builtin modules use no conditionals.
		var ast = effectiveAst(state)
			?? new compiler.syntax.Parser(new compiler.syntax.Lexer(state.source).tokenize()).parseProgram();
		for (declaration in ast.classes)
			if (sourceName(declaration.name) == sourceName(module))
				for (method in declaration.methods)
					if (method.isStatic && method.visibility.reachable(false) && method.arguments.length > 0
						&& (prefix.length == 0 || StringTools.startsWith(method.name, prefix))) {
						var names:Map<String, String> = [];
						bindTypeParameters(method.arguments[0].type, receiver, method.typeParameters ?? [], names);
						addMember(method.name, "method",
							'${method.name}(${[for (index in 1...method.arguments.length) (AstPredicates.isOptionalArgument(method.arguments[index]) ? "?" : "") + typeName(method.arguments[index].type, names)].join(",")}):${typeName(method.result, names)}',
							prefix, result, seen);
					}
	}

	/** Maps each of `parameters` that `declared` names to the part of `actual` at its place, as display text. */
	static function bindTypeParameters(declared:Null<AstType>, actual:CompilerType, parameters:Array<String>,
			names:Map<String, String>):Void
		switch [declared, actual] {
			case [NamedType(name), _] if (parameters.indexOf(name) >= 0):
				names.set(name, compilerTypeName(actual));
			case [ArrayType(element), TArray(value)] | [NullableType(element), TNullable(value)]:
				bindTypeParameters(element, value, parameters, names);
			case [MapType(key, value), TMap(actualKey, actualValue)]:
				bindTypeParameters(key, actualKey, parameters, names);
				bindTypeParameters(value, actualValue, parameters, names);
			default:
		}

	static function addClassMembers(state:ModuleState, ast:compiler.syntax.Ast.AstProgram,
			declaration:compiler.syntax.Ast.AstClass, isStatic:Bool, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		for (field in declaration.fields)
			if (field.isStatic == isStatic && (prefix.length == 0 || StringTools.startsWith(field.name, prefix)))
				addMember(field.name, "field", '${field.name}:${fieldTypeText(state, ast, declaration.name, field)}',
					prefix, result, seen);
		for (method in declaration.methods)
			if (method.isStatic == isStatic && (prefix.length == 0 || StringTools.startsWith(method.name, prefix)))
				addMember(method.name, "method", methodDetail(state, ast, declaration.name, method), prefix, result,
					seen);
	}

	/** An enum's static members, or a value's per-case constants and instance methods; never a constant's getter. */
	static function addEnumMembers(state:ModuleState, ast:compiler.syntax.Ast.AstProgram,
			declaration:compiler.syntax.Ast.AstEnum, isStatic:Bool, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>):Void {
		if (!isStatic)
			for (constant in declaration.constants ?? [])
				if (prefix.length == 0 || StringTools.startsWith(constant.name, prefix))
					addMember(constant.name, "field", '${constant.name}:${typeName(constant.type)}', prefix, result,
						seen);
		for (method in declaration.methods ?? [])
			if (method.isStatic == isStatic && !EnumConstants.isGetter(method.name)
				&& (prefix.length == 0 || StringTools.startsWith(method.name, prefix)))
				addMember(method.name, "method", methodDetail(state, ast, declaration.name, method), prefix, result,
					seen);
	}

	/** Adds matching document declarations to completion without formatting details for non-matching names. */
	static function addDocumentCompletionSymbols(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		inline function matches(name:String):Bool
			return prefix.length == 0 || StringTools.startsWith(name, prefix);
		for (fn in ast.functions)
			if (matches(fn.name))
				addMember(fn.name, "function", '${fn.name}():${resultText(state, ast, null, fn)}', prefix, result,
					seen);
		for (alias in ast.aliases)
			if (matches(alias.name))
				addMember(alias.name, "type",
					'typedef ${alias.name}${alias.typeParameters.length == 0 ? "" : "<" + alias.typeParameters.join(",") + ">"}=${typeName(alias.type)}',
					prefix, result, seen);
		for (interfaceDecl in ast.interfaces) {
			if (matches(interfaceDecl.name))
				addMember(interfaceDecl.name, "interface", 'interface ${interfaceDecl.name}', prefix, result, seen);
			for (method in interfaceDecl.methods)
				if (matches(method.name))
					addMember(method.name, "method", '${method.name}():${typeName(method.result)}', prefix, result,
						seen);
		}
		for (enumDecl in ast.enums) {
			if (matches(enumDecl.name))
				addMember(enumDecl.name, "enum", 'enum ${enumDecl.name}', prefix, result, seen);
			for (caseDecl in enumDecl.cases)
				if (matches(caseDecl.name))
					addMember(caseDecl.name, "enumCase",
						'${enumDecl.name}.${caseDecl.name}(${[for (param in caseDecl.params) (param.optional ? "?" : "") + typeName(param.type)].join(",")})',
						prefix, result, seen);
		}
		for (classDecl in ast.classes) {
			if (matches(classDecl.name))
				addMember(classDecl.name, classDecl.isStruct == true ? "struct" : "class",
					'${classDecl.isStruct == true ? "struct" : "class"} ${classDecl.name}', prefix, result, seen);
			for (field in classDecl.fields)
				if (matches(field.name))
					addMember(field.name, "field", '${field.name}:${fieldTypeText(state, ast, classDecl.name, field)}',
						prefix, result, seen);
			for (method in classDecl.methods)
				if (matches(method.name))
					addMember(method.name, "method",
						'${method.name}():${resultText(state, ast, classDecl.name, method)}',
						prefix, result, seen);
		}
	}

	static function addMember(label:String, kind:String, detail:String, prefix:String, result:Array<CompletionItem>,
			seen:Map<String, Bool>, ?rank:Int = 3, ?insertText:String,
			?identity:String, ?importPath:String):Void {
		if ((prefix.length == 0 || StringTools.startsWith(label, prefix)) && !seen.exists(label)) {
			seen.set(label, true);
			result.push({
				label: label,
				kind: kind,
				detail: detail,
				sortText: Std.string(rank) + "_" + label,
				insertText: insertText,
				identity: identity,
				importPath: importPath
			});
		}
	}

	function importEdit(state:ModuleState, importPath:String):Null<TextEdit> {
		var ast = effectiveAst(state), tokens = effectiveTokens(state);
		if (ast == null || tokens == null || [for (entry in ast.imports) entry.path].indexOf(importPath) >= 0)
			return null;
		var separator = importPath.lastIndexOf("."),
			targetPackage = separator < 0 ? "" : importPath.substring(0, separator),
			currentPackage = ast.packageName == null ? "" : Std.string(ast.packageName);
		if (targetPackage == currentPackage)
			return null;
		var insertion = 0;
		for (index in 0...tokens.length)
			if (tokens.kind(TokenId.ofRow(index)) == Semicolon
				&& index > 0
				&& (tokens.kind(TokenId.ofRow(index - 1)) == Identifier
				|| tokens.kind(TokenId.ofRow(index - 1)) == Package)) {
				var cursor = index - 1;
				while (cursor >= 0
					&& (tokens.kind(TokenId.ofRow(cursor)) == Identifier || tokens.kind(TokenId.ofRow(cursor)) == Dot))
					cursor--;
				if (cursor >= 0
					&& (tokens.kind(TokenId.ofRow(cursor)) == Import || tokens.kind(TokenId.ofRow(cursor)) == Package))
					insertion = tokens.end(TokenId.ofRow(index));
			}
		var replacement = insertion == 0 ? 'import $importPath;\n' : '\nimport $importPath;';
		return {
			path: state.source.path,
			span: state.source.span(insertion, insertion),
			replacement: replacement,
			revision: state.revision,
			stale: false
		};
	}

	static function sortCompletion(result:Array<CompletionItem>):Void
		result.sort((left, right) -> Reflect.compare(left.sortText, right.sortText));

	static function completionResult(result:Array<CompletionItem>, ?workspaceIncomplete:Bool = false):CompletionResult {
		var incomplete = workspaceIncomplete || result.length > MAX_COMPLETION_ITEMS;
		return {items: incomplete ? result.slice(0, MAX_COMPLETION_ITEMS) : result, isIncomplete: incomplete};
	}

	static function sameSpan(left:SourceSpan, right:SourceSpan):Bool
		return left.file.path == right.file.path && left.start == right.start && left.end == right.end;

	static function assignmentFollows(source:SourceFile, position:Int):Bool {
		while (position < source.bytes.length) {
			var code = source.bytes.get(position);
			if (code != 32 && code != 9 && code != 10 && code != 13)
				break;
			position++;
		}
		if (position >= source.bytes.length)
			return false;
		var current = source.bytes.get(position),
			next = position + 1 < source.bytes.length ? source.bytes.get(position + 1) : -1;
		if (current == "=".code)
			return next != "=".code && next != ">".code;
		return (current == "+".code || current == "-".code || current == "*".code || current == "/".code
			|| current == "%".code || current == "&".code
			|| current == "|".code || current == "^".code)
			&& next == "=".code;
	}

	function semanticTokenType(model:Null<SemanticModel>, position:Int, cache:Map<String, String>):String {
		if (model == null)
			return "variable";
		var id = model.index.symbolIdAt(position + 1);
		if (id == null)
			return "variable";
		var key = Std.string(id), cached = cache.get(key);
		if (cached != null)
			return cached;
		var symbol = model.index.symbol(id);
		if (symbol == null) {
			var resolved = compiler.semanticWorkspace.indexedSymbol(id);
			if (resolved != null)
				symbol = resolved.symbol;
		}
		if (symbol == null)
			return "variable";
		var type = switch symbol.kind {
			case DeclarationKind.Alias, DeclarationKind.Abstract: "type";
			case DeclarationKind.Class: "class";
			case DeclarationKind.Interface: "interface";
			case DeclarationKind.Enum: "enum";
			case DeclarationKind.EnumCase: "enumMember";
			case DeclarationKind.TypeParameter: "typeParameter";
			case DeclarationKind.Function: "function";
			case DeclarationKind.Member:
				compiler.semanticWorkspace.indexedSignature(symbol.id) != null ? "method" : Std.string(symbol.id)
					.indexOf(":local:") >= 0 ? "variable" : "property";
		};
		cache.set(key, type);
		return type;
	}

	static function isParameterToken(tokens:TokenTable, index:Int):Bool {
		if (index + 1 >= tokens.length || tokens.kind(TokenId.ofRow(index + 1)) != Colon)
			return false;
		var depth = 0, cursor = index - 1;
		while (cursor >= 0) {
			switch tokens.kind(TokenId.ofRow(cursor)) {
				case RightParen:
					depth++;
				case LeftParen:
					if (depth == 0)
						return cursor > 0 && (tokens.kind(TokenId.ofRow(cursor - 1)) == Identifier
							|| tokens.kind(TokenId.ofRow(cursor - 1)) == New);
					depth--;
				case LeftBrace, RightBrace, Semicolon:
					return false;
				default:
			}
			cursor--;
		}
		return false;
	}

	static function hasDeclarationModifier(tokens:TokenTable, index:Int, modifier:TokenKind):Bool {
		var cursor = index - 1;
		while (cursor >= 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			if (kind == modifier)
				return true;
			if (kind == LeftBrace || kind == RightBrace || kind == Semicolon)
				return false;
			cursor--;
		}
		return false;
	}

	static function semanticDeclaration(model:SemanticModel, id:SemanticSymbolId, span:SourceSpan):Bool {
		var locations = model.index.locations(id);
		return locations.length > 0 && sameSpan(locations[0], span);
	}

	static function addCommentTokens(file:compiler.core.Source.SourceFile, result:Array<SemanticToken>):Void {
		var source = file.text, position = 0;
		while (position + 1 < source.length) {
			var quote = source.charAt(position);
			if (quote == "\"" || quote == "'") {
				position++;
				while (position < source.length) {
					if (source.charAt(position) == "\\")
						position += 2;
					else if (source.charAt(position++) == quote)
						break;
				}
				continue;
			}
			if (source.charAt(position) != "/") {
				position++;
				continue;
			}
			var next = source.charAt(position + 1), start = position;
			if (next == "/") {
				position += 2;
				while (position < source.length && source.charCodeAt(position) != 10)
					position++;
				addSemanticSpan(file, file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(position),
					"comment", [], result);
			} else if (next == "*") {
				position += 2;
				while (position + 1 < source.length
					&& !(source.charAt(position) == "*" && source.charAt(position + 1) == "/"))
					position++;
				position = Std.int(Math.min(source.length, position + 2));
				addSemanticSpan(file, file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(position),
					"comment", [], result);
			} else
				position++;
		}
	}

	static function addSemanticSpan(file:compiler.core.Source.SourceFile, start:Int, end:Int, type:String,
			modifiers:Array<String>,
			result:Array<SemanticToken>):Void {
		var partStart = start, position = start;
		while (position < end) {
			if (file.bytes.get(position) == "\n".code) {
				if (position > partStart)
					result.push({span: file.span(partStart, position), type: type, modifiers: modifiers.copy()});
				partStart = position + 1;
			}
			position++;
		}
		if (end > partStart)
			result.push({span: file.span(partStart, end), type: type, modifiers: modifiers.copy()});
	}

	static function completionTypeCompatible(actual:CompilerType, expected:CompilerType):Bool {
		if (TypeRelations.equals(actual, expected))
			return true;
		return switch expected {
			case TDynamic: true;
			case TNullable(element): completionTypeCompatible(actual, element);
			default: false;
		};
	}

	function addParameterHints(path:String, tokens:TokenTable, open:Int, start:Int, end:Int,
			result:Array<InlayHint>):Void {
		var signature = signatureHelp(path, tokens.end(TokenId.ofRow(open)));
		if (signature == null || signature.parameters.length == 0)
			return;
		var depth = 1, argument = 0, cursor = open + 1, argumentStart = cursor;
		while (cursor < tokens.length && depth > 0) {
			var kind = tokens.kind(TokenId.ofRow(cursor));
			switch kind {
				case LeftParen, LeftBracket, LeftBrace:
					depth++;
				case RightParen, RightBracket, RightBrace:
					depth--;
					if (depth == 0) {
						addParameterHint(tokens, argumentStart, cursor, argument, signature.parameters, start, end,
							result);
						break;
					}
				case Comma:
					if (depth == 1) {
						addParameterHint(tokens, argumentStart, cursor, argument++, signature.parameters, start, end,
							result);
						argumentStart = cursor + 1;
					}
				default:
			}
			cursor++;
		}
	}

	static function addParameterHint(tokens:TokenTable, startIndex:Int, endIndex:Int, argument:Int,
			parameters:Array<String>,
			rangeStart:Int, rangeEnd:Int, result:Array<InlayHint>):Void {
		if (argument >= parameters.length || startIndex >= endIndex)
			return;
		var first = TokenId.ofRow(startIndex),
			parameter = parameters[argument],
			separator = parameter.indexOf(":"),
			name = separator < 0 ? parameter : parameter.substring(0, separator);
		if (tokens.start(first) < rangeStart || tokens.start(first) > rangeEnd || tokens.kind(first) == Identifier
			&& tokens.text(first) == name)
			return;
		result.push({
			position: tokens.start(first),
			label: name + ":",
			kind: "parameter",
			paddingLeft: false,
			paddingRight: true
		});
	}

	function indexedWorkspaceSymbols(state:ModuleState):Array<WorkspaceSymbol> {
		var cached = workspaceIndex.get(state.name);
		if (cached != null && cached.revision == state.revision)
			return cached.symbols;
		var ast = effectiveAst(state);
		if (ast == null)
			try {
				var conditional = ConditionalCompilation.process(state.source, editorDefines);
				ast = new Parser(new Lexer(state.source, conditional.text).tokenizeTable()).parseProgram();
			} catch (_:CompileError) {}
		var result:Array<WorkspaceSymbol> = [];
		if (ast != null) {
			for (fn in ast.functions)
				addWorkspaceSymbol(result, state, fn.name, "function", null,
					'${fn.name}():${resultText(state, ast, null, fn)}',
					fn.span);
			for (alias in ast.aliases)
				addWorkspaceSymbol(result, state, alias.name, "type", null,
					'typedef ${alias.name}=${typeName(alias.type)}', alias.span);
			for (decl in ast.abstracts)
				addWorkspaceSymbol(result, state, decl.name, "type", null,
					(decl.values == null ? 'abstract ' : 'enum abstract ') + decl.name, decl.span);
			for (decl in ast.interfaces) {
				addWorkspaceSymbol(result, state, decl.name, "interface", null, 'interface ${decl.name}', decl.span);
				for (method in decl.methods)
					addWorkspaceSymbol(result, state, method.name, "method", decl.name,
						'${method.name}():${typeName(method.result)}', method.span);
			}
			for (decl in ast.enums) {
				addWorkspaceSymbol(result, state, decl.name, "enum", null, 'enum ${decl.name}', decl.span);
				for (item in decl.cases)
					addWorkspaceSymbol(result, state, item.name, "enumCase", decl.name, decl.name + "." + item.name,
						item.span);
				for (constant in decl.constants ?? [])
					addWorkspaceSymbol(result, state, constant.name, "field", decl.name,
						'${constant.name}:${typeName(constant.type)}', constant.span);
				for (method in decl.methods ?? [])
					if (!EnumConstants.isGetter(method.name))
						addWorkspaceSymbol(result, state, method.name, "method", decl.name,
							'${method.name}():${resultText(state, ast, decl.name, method)}', method.span);
			}
			for (decl in ast.classes) {
				addWorkspaceSymbol(result, state, decl.name, "class", null, 'class ${decl.name}', decl.span);
				for (field in decl.fields)
					addWorkspaceSymbol(result, state, field.name, "field", decl.name,
						'${field.name}:${fieldTypeText(state, ast, decl.name, field)}', field.span);
				for (method in decl.methods)
					addWorkspaceSymbol(result, state, method.name, "method", decl.name,
						'${method.name}():${resultText(state, ast, decl.name, method)}', method.span);
			}
		}
		workspaceIndex.set(state.name, {revision: state.revision, symbols: result});
		return result;
	}

	function documentationFor(state:ModuleState, span:SourceSpan):SymbolDocumentation {
		var cached = documentationIndex.get(state.name);
		if (cached == null || cached.revision != state.revision) {
			cached = {revision: state.revision, comments: DocumentationTools.scan(state.source)};
			documentationIndex.set(state.name, cached);
		}
		return DocumentationTools.forSpan(state.source, cached.comments, span);
	}

	function indexedStructure(state:ModuleState):StructuralIndexEntry {
		var cached = structuralIndex.get(state.name);
		if (cached != null && cached.revision == state.revision)
			return cached;
		var folds:Array<FoldingRegion> = [],
			containers:Array<SourceSpan> = [],
			tokens = effectiveTokens(state),
			source = state.source;
		if (tokens != null) {
			var braces:Array<TokenId> = [],
				firstImport:Null<Int> = null,
				lastImport:Null<Int> = null,
				inImport = false;
			for (row in 0...tokens.length) {
				var token = TokenId.ofRow(row);
				switch tokens.kind(token) {
					case LeftBrace:
						braces.push(token);
					case RightBrace:
						var open = braces.pop();
						if (open != null) {
							var span = source.span(tokens.start(open), tokens.end(token));
							folds.push({span: span, kind: "region"});
							containers.push(span);
						}
					case Import:
						inImport = true;
						if (firstImport == null)
							firstImport = tokens.start(token);
					case Semicolon:
						if (inImport) {
							lastImport = tokens.end(token);
							inImport = false;
						}
					default:
				}
			}
			if (firstImport != null && lastImport != null)
				folds.push({span: source.span(firstImport, lastImport), kind: "imports"});
		}
		for (span in commentSpans(source.text, source)) {
			folds.push({span: span, kind: "comment"});
			containers.push(span);
		}
		addConditionalFolds(source, folds, containers);
		for (symbol in indexedWorkspaceSymbols(state))
			containers.push(symbol.span);
		containers.push(source.span(0, source.bytes.length));
		folds.sort((left, right) -> Reflect.compare(left.span.start, right.span.start));
		structuralIndex.set(state.name, cached = {revision: state.revision, folds: folds, containers: containers});
		return cached;
	}

	static function commentSpans(text:String, file:compiler.core.Source.SourceFile):Array<SourceSpan> {
		var result:Array<SourceSpan> = [], position = 0;
		while (position + 1 < text.length) {
			var quote = text.charAt(position);
			if (quote == "\"" || quote == "'") {
				position++;
				while (position < text.length)
					if (text.charAt(position) == "\\")
						position += 2;
					else if (text.charAt(position++) == quote)
						break;
				continue;
			}
			var marker = text.substr(position, 2), start = position;
			if (marker == "//") {
				var newline = text.indexOf("\n", position + 2);
				position = newline < 0 ? text.length : newline;
				result.push(file.span(file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(position)));
			} else if (marker == "/*") {
				var close = text.indexOf("*/", position + 2);
				position = close < 0 ? text.length : close + 2;
				result.push(file.span(file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(position)));
			} else
				position++;
		}
		return result;
	}

	static function addConditionalFolds(file:compiler.core.Source.SourceFile, folds:Array<FoldingRegion>,
			containers:Array<SourceSpan>):Void {
		var source = file.text, offset = 0, stack:Array<Int> = [];
		while (offset < source.length) {
			var newline = source.indexOf("\n", offset),
				end = newline < 0 ? source.length : newline + 1,
				line = StringTools.trim(source.substring(offset, end));
			if (StringTools.startsWith(line, "#if"))
				stack.push(offset);
			else if (StringTools.startsWith(line, "#end")) {
				var start = stack.pop();
				if (start != null) {
					var span = file.span(file.byteOffsetForStringOffset(start), file.byteOffsetForStringOffset(end));
					folds.push({span: span, kind: "region"});
					containers.push(span);
				}
			}
			offset = end;
		}
	}

	function addWorkspaceSymbol(result:Array<WorkspaceSymbol>, state:ModuleState, name:String, kind:String,
			container:Null<String>, detail:String,
			span:SourceSpan):Void {
		var documentation = documentationFor(state, span);
		result.push({
			identity: state.name + ":" + kind + ":" + (container == null ? "" : container + ".") + name,
			name: name,
			kind: kind,
			container: container,
			detail: detail,
			path: state.source.path,
			span: span,
			revision: state.revision,
			documentation: documentation.markdown,
			deprecated: documentation.deprecated
		});
	}

	static function tagResults<T>(results:Array<T>, state:ModuleState):Void {
		var revision = snapshotRevision(state),
			stale = revision != state.revision;
		for (result in results) {
			Reflect.setField(result, "revision", revision);
			Reflect.setField(result, "stale", stale);
		}
	}

	static function snapshotRevision(state:ModuleState):Int
		return state.ast != null || state.recoveredSemanticModel != null ? state.revision : state.lastGoodRevision;

	function stateFor(path:String):Null<ModuleState>
		return compiler.moduleForPath(path);

	static function effectiveAst(state:ModuleState):Null<compiler.syntax.Ast.AstProgram>
		return state.ast != null ? state.ast : state.recoveredAst != null ? state.recoveredAst : state.lastGoodAst;

	static function effectiveTokens(state:ModuleState):TokenTable
		return state.ast != null ? state.tokens : state.recoveredAst != null
			? state.recoveredTokens : state.lastGoodTokens;

	static function effectiveSemanticModel(state:ModuleState):Null<compiler.semantic.SemanticModel>
		return state.ast != null ? state.semanticModel : state.recoveredSemanticModel != null
			? state.recoveredSemanticModel : state.lastGoodSemanticModel;

	static function addRecoveredLocals(ast:compiler.syntax.Ast.AstProgram, position:Int, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		for (fn in ast.functions)
			addRecoveredFunctionLocals(fn, position, prefix, result, seen);
		for (owner in ast.classes)
			for (fn in owner.methods)
				addRecoveredFunctionLocals(fn, position, prefix, result, seen);
		for (owner in ast.interfaces)
			for (fn in owner.methods)
				addRecoveredFunctionLocals(fn, position, prefix, result, seen);
		for (owner in ast.abstracts)
			for (fn in owner.methods)
				addRecoveredFunctionLocals(fn, position, prefix, result, seen);
	}

	static function addRecoveredFunctionLocals(fn:compiler.syntax.Ast.AstFunction, position:Int, prefix:String,
			result:Array<CompletionItem>, seen:Map<String, Bool>):Void {
		if (position < fn.span.start || position > fn.span.end)
			return;
		for (argument in fn.arguments)
			addMember(argument.name, "variable", argument.name + ":" + typeName(argument.type), prefix, result, seen,
				2);
		for (statement in fn.body.statements)
			switch statement {
				case UninitializedDeclaration(name, type, span, _) if (span.start <= position):
					addMember(name, "variable", name + ":" + typeName(type), prefix, result, seen, 2);
				case VarDeclaration(name, type, _, span, _) if (span.start <= position):
					addMember(name, "variable", name + ":" + (type == null ? "Dynamic" : typeName(type)), prefix,
						result, seen, 2);
				default:
			}
	}

	static function recoveredQualifierType(ast:compiler.syntax.Ast.AstProgram, qualifier:String,
			position:Int):Null<CompilerType> {
		for (fn in ast.functions) {
			var found = recoveredFunctionLocalType(fn, qualifier, position);
			if (found != null)
				return found;
		}
		for (owner in ast.classes)
			for (fn in owner.methods)
				if (position >= fn.span.start && position <= fn.span.end) {
					if (qualifier == "this")
						return TInstance(compiler.types.Type.NominalKind.Class, DeclarationId.of(owner.name), []);
					var found = recoveredFunctionLocalType(fn, qualifier, position);
					if (found != null)
						return found;
				}
		return null;
	}

	static function recoveredFunctionLocalType(fn:compiler.syntax.Ast.AstFunction, name:String,
			position:Int):Null<CompilerType> {
		if (position < fn.span.start || position > fn.span.end)
			return null;
		for (argument in fn.arguments)
			if (argument.name == name)
				return recoveredCompilerType(argument.type);
		var found:Null<CompilerType> = null;
		for (statement in fn.body.statements)
			switch statement {
				case UninitializedDeclaration(local, type, span, _) if (local == name && span.start <= position):
					found = recoveredCompilerType(type);
				case VarDeclaration(local, type, initializer, span, _) if (local == name && span.start <= position):
					found = type == null ? recoveredExpressionType(initializer) : recoveredCompilerType(type);
				default:
			}
		return found;
	}

	static function recoveredExpressionType(expression:compiler.syntax.Ast.AstExpression):CompilerType
		return switch expression {
			case StringLiteral(_, _): TString;
			case IntegerLiteral(_, _), HexBitsLiteral(_, _): TInt;
			case FloatLiteral(_, _): TFloat;
			case BoolLiteral(_, _): TBool;
			case New(name, _, _),
				NewGeneric(name, _, _, _): TInstance(compiler.types.Type.NominalKind.Class, DeclarationId.of(name), []);
			case ArrayLiteral(_, _): TArray(TDynamic);
			case MapLiteral(_, _): TMap(TDynamic, TDynamic);
			default: TDynamic;
		};

	static function recoveredCompilerType(type:AstType):CompilerType
		return switch type {
			case IntType: TInt;
			case BoolType: TBool;
			case FloatType: TFloat;
			case StringType: TString;
			case VoidType: TVoid;
			case ArrayType(element): TArray(recoveredCompilerType(element));
			case MapType(key, value): TMap(recoveredCompilerType(key), recoveredCompilerType(value));
			case NullableType(element): TNullable(recoveredCompilerType(element));
			case NamedType(name),
				AppliedType(name, _): TInstance(compiler.types.Type.NominalKind.Class, DeclarationId.of(name), []);
			default: TDynamic;
		};

	static function identifierPrefix(source:SourceFile, position:Int):String {
		var end = position < 0 ? 0 : position > source.bytes.length ? source.bytes.length : position, start = end;
		while (start > 0 && isIdentifierPart(source.bytes.get(start - 1)))
			start--;
		return source.slice(start, end);
	}

	static function memberQualifier(source:SourceFile, position:Int, qualified:Bool = false):Null<String> {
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
		var model = effectiveSemanticModel(state);
		if (model == null)
			return null;
		var signatures = model.index.inferredSignatures;
		if (owner != null)
			return signatures.get(ModuleCanonicalizer.declaredTypePath(state.name, ast, owner) + "." + fn.name);
		var qualified = signatures.get(state.name + "." + fn.name);
		return qualified != null ? qualified : signatures.get(fn.name);
	}

	/** `fn`'s result type as text: its annotation, or the one typing gave it. */
	static function resultText(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, owner:Null<String>,
			fn:compiler.syntax.Ast.AstFunction):String {
		var signature = inferredSignature(state, ast, owner, fn),
			inferred = signature == null ? null : signature.result;
		return inferred == null ? typeName(fn.result) : compilerTypeName(inferred);
	}

	/** `name(arguments):result` for the method `fn` of class `owner`, with the types typing gave its unannotated parts. */
	static function methodDetail(state:ModuleState, ast:compiler.syntax.Ast.AstProgram, owner:String,
			fn:compiler.syntax.Ast.AstFunction):String {
		var signature = inferredSignature(state, ast, owner, fn),
			arguments = [for (index in 0...fn.arguments.length) {
				var inferred = signature == null
					|| index >= signature.arguments.length ? null : signature.arguments[index];
				inferred == null ? typeName(fn.arguments[index].type) : compilerTypeName(inferred);
			}];
		return '${fn.name}(${arguments.join(",")}):${resultText(state, ast, owner, fn)}';
	}

	static function compilerTypeName(type:CompilerType):String
		return compiler.semantic.SemanticSignature.display(type);
}
