package compiler.compilation;

import compiler.CompilerBase;
import compiler.CompilerBase.BaseAnalysisResult as AnalysisResult;
import compiler.compilation.FailedBodies.KeptFailure;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.PeakProbe;
import compiler.modules.ModuleOutline;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.modules.SharedHelperModule;
import compiler.core.WideDigest;
import compiler.types.AccessorSignatures;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationFacts.UnitReads;
import compiler.semantic.DeclarationPrints;
import compiler.semantic.DeclarationReads;
import compiler.semantic.GeneratedNames;
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.ModuleScope;
import compiler.semantic.ProgramNames;
import compiler.semantic.ProgramPurity;
import compiler.semantic.SemanticAssembly;
import compiler.semantic.SemanticProgram;
import compiler.semantic.UnitKind;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstBody.AstBodyBuilder;
import compiler.syntax.AstFunctions;
import compiler.syntax.CanonicalDigest;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedDeclarations;
import compiler.types.typing.BodyTyper;
import compiler.types.analysis.Scope;
import compiler.types.typing.TypingFailure;
import compiler.types.typing.TypingSession;
import compiler.types.typing.UnitRecords;
import std.time.Clock;

private class CheckedModule {
	public final previous:ModuleState;
	public final writable:ModuleState;
	public final ast:AstProgram;
	public final targets:Array<FastBodyTarget> = [];
	public final typed:Array<TypedFunction> = [];
	public final partial:Array<TypedFunction> = [];

	public function new(previous:ModuleState, writable:ModuleState, ast:AstProgram) {
		this.previous = previous;
		this.writable = writable;
		this.ast = ast;
	}
}

/** All work is private to the edit until every checked module can be kept. */
private class SingleFileEdit {
	public final dirty:CheckedModule;
	public final modules:Array<CheckedModule>;
	public final owners:Map<String, String> = [];
	public final retyped:Array<String> = [];
	public var typedCount = 0;
	public final tolerated:Array<Diagnostic> = [];
	public final toleratedIn:Array<Null<String>> = [];
	public var errors:Array<Diagnostic> = [];

	public function new(dirty:CheckedModule) {
		this.dirty = dirty;
		modules = [dirty];
	}
}

/** Only declaration edits need a query transaction or a reverse dependency walk. */
private class MemberPatch {
	public final reads:DeclarationReads;
	public final affected:Map<Int, Bool> = [];
	public final deferred:Map<String, Map<String, Bool>> = [];
	public final fields:Array<{cls:AstClass, field:AstField}> = [];
	public final genericChecks:Array<{key:String, fn:AstFunction, owner:String, isStatic:Bool}> = [];
	public var changes:Null<{rollback:() -> Void, commit:() -> Void}>;
	public var started = false;

	public function new(facts:DeclarationFacts) {
		reads = new DeclarationReads(facts, false);
	}
}

private typedef FastBodyTarget = {
	final canonicalName:String;
	final owner:Null<String>;
	final isStatic:Bool;
	final classDecl:Null<AstClass>;
	var fn:AstFunction;
	final bodyChanged:Bool;
	final shiftDelta:Int;
	final oldFile:Null<compiler.core.Source.SourceFile>;
}

private typedef ClassMemberDiff = {
	final changedFields:Map<String, Bool>;
	final removedFieldInits:Array<String>;
	final changedMethods:Map<String, Bool>;
	final shiftedMethods:Array<FastBodyTarget>;
	final removedMethods:Array<String>;
	final onlyAddedFields:Bool;
}

/** Runs compiler analysis transactionally without assembling or publishing a runtime artifact. */
class AnalysisTransaction {
	static inline final MAX_FAST_SHIFTED_FUNCTIONS = 64;

	/** How many edited modules an editor's fast path types: those edited since the last analysis, which are one but for a rename. */
	static inline final MAX_FAST_MODULES = 8;

	static final CLASS_HEADER_SKIP = ["methods"];
	static final FUNCTION_BODY_SKIP = ["statements"];

	final compiler:CompilerBase;
	final entryModule:String;
	final token:Null<CancellationToken>;

	/** Fail, as a build does, when the program has no executable entry point. */
	final requireEntry:Bool;

	/** Modules this analysis types beside the compiler's roots, whatever its entry reaches. */
	final roots:Array<String>;

	/** Build the semantic models an editor reads (`Compiler.analyze`). */
	final indexSemantics:Bool;

	/** The caller lowers the typed program (`Compiler.analyze`). */
	final lowers:Bool;

	/** Tolerate missing modules and unknown types or variables (`AnalysisRequest.tolerateUnresolved`). */
	final tolerateUnresolved:Bool;

	/** Keep the program when only bodies fail, without tolerating anything (`AnalysisRequest.keepsFailedBodies`). */
	final keepsFailedBodies:Bool;

	/** Modules whose typed bodies are indexed (`AnalysisRequest.indexedBodyModules`), or null for all. */
	final indexedBodyModules:Null<Map<String, Bool>>;

	/** Type a module that does not parse as the parser repairs it (`AnalysisRequest.repairsSyntax`). */
	final repairsSyntax:Bool;

	/** The caller reads the typed bodies itself (`AnalysisRequest.readsBodies`). */
	final readsBodies:Bool;

	/** The caller describes the declarations from their source text (`AnalysisRequest.describesDeclarations`). */
	final describesDeclarations:Bool;

	/** The caller permits fast no-op and single-file body-only checks without `indexSemantics` (`AnalysisRequest.fastCheck`). */
	final fastCheck:Bool;

	/** How much is left for later (`AnalysisRequest.bodyLoading`): `Full` without `indexedBodyModules`. */
	final bodyLoading:BodyLoading;

	public function new(compiler:CompilerBase, entryModule:String, token:Null<CancellationToken>,
			request:CompilerBase.BaseAnalysisRequest) {
		this.requireEntry = request.requireEntry ?? false;
		this.lowers = request.lowers ?? false;
		this.indexSemantics = request.indexSemantics ?? true;
		this.roots = request.roots ?? [];
		this.tolerateUnresolved = request.tolerateUnresolved ?? false;
		this.keepsFailedBodies = request.keepsFailedBodies ?? false;
		this.indexedBodyModules = request.indexedBodyModules;
		this.repairsSyntax = request.repairsSyntax ?? false;
		this.readsBodies = request.readsBodies ?? false;
		this.describesDeclarations = request.describesDeclarations ?? false;
		this.fastCheck = request.fastCheck ?? false;
		bodyLoading = request.indexedBodyModules == null ? Full : request.bodyLoading ?? Full;
		this.compiler = compiler;
		this.entryModule = entryModule;
		this.token = token;
	}

	public function run(allowRestart:Bool = true):AnalysisResult {
		var snapshot = compiler.state,
			startedAt = Clock.unixTime() * 1000.0;
		var fastResult = tryFastAnalysis(snapshot, startedAt);
		if (fastResult != null)
			return fastResult;
		var candidate = snapshot.copyForCandidate();
		// Diagnostics are cleared where the analysis will look: from the entry and the modules every entry includes.
		var diagnosticWork = [entryModule].concat(compiler.rootModules).concat(roots),
			diagnosticSeen:Map<String, Bool> = [],
			diagnosticCursor = 0;
		while (diagnosticCursor < diagnosticWork.length) {
			var name = diagnosticWork[diagnosticCursor++];
			if (diagnosticSeen.exists(name))
				continue;
			var state = candidate.modules.get(name);
			if (state == null)
				continue;
			diagnosticSeen.set(name, true);
			if (state.diagnostics.length > 0)
				candidate.writableState(name, snapshot.modules).diagnostics = [];
			for (dependency in state.dependencies)
				diagnosticWork.push(dependency);
		}
		try {
			var context = new CompilationContext(compiler, candidate, indexSemantics, requireEntry, lowers,
				tolerateUnresolved, indexedBodyModules, repairsSyntax, readsBodies, keepsFailedBodies);
			// A restart, after a body this run left out was needed, loads everything.
			context.bodyLoading = allowRestart ? bodyLoading : Full;
			context.allowRestoredHeaders = allowRestart && fastCheck && !lowers && !indexSemantics && !readsBodies
				&& !repairsSyntax
				&& !describesDeclarations && !keepsFailedBodies && snapshot.semanticProgram == null;
			for (root in roots)
				if (context.rootModules.indexOf(root) < 0)
					context.rootModules.push(root);
			var frontend = FrontendCompilation.run(context, entryModule, token, snapshot.modules, startedAt, false,
				indexSemantics);
			var typed = frontend.typedProgram;
			if (typed == null)
				throw new InternalError("An analysis keeps its typed program");
			// A module the parser repaired fails the analysis (`ModuleState.syntaxRepairs`): the typing did with its errors, and one
			// outside the program, which nothing typed, does here.
			var failure = frontend.failure,
				failedProgram:Map<String, Bool> = failure == null
					? [] : [for (name in frontend.moduleNames) name => true];
			for (name => state in candidate.modules)
				if (state.syntaxRepairs.length > 0 && !failedProgram.exists(name))
					throw new CompileError(state.syntaxRepairs[0], state.syntaxRepairs.slice(1));
			candidate.lastTypedProgram = typed;
			candidate.lastProgramFacts = frontend.programFacts;
			candidate.typedDeclarations = TypedDeclarations.of(typed);
			for (name in frontend.moduleNames) {
				var state = candidate.modules.get(name);
				if (state == null)
					throw new InternalError('missing module "$name"');
				if (state.lastGoodRevision != state.revision) {
					state = candidate.writableState(name, snapshot.modules);
					state.commitLastGood();
				}
			}
			compiler.adoptCandidate(candidate);
			// The program is kept with what stands for the bodies that failed, for the next edit to start from (`FailedBodies`).
			if (failure != null)
				throw new KeptFailure(failure.diagnostics, frontend.moduleNames);
			var diagnosticModules:Array<String> = [];
			for (name => state in candidate.modules) {
				var previous = snapshot.modules.get(name);
				if (previous == state)
					continue;
				if (previous == null
					|| ((previous.diagnostics.length > 0 || state.diagnostics.length > 0)
					&& diagnosticFingerprint(previous.diagnostics) != diagnosticFingerprint(state.diagnostics)))
					diagnosticModules.push(name);
			}
			std.Comparison.sort(diagnosticModules);
			var namespaceUses:Array<compiler.semantic.AliasTable.ModuleNamespaceUse> = [];
			for (name in frontend.moduleNames) {
				var state = candidate.modules.get(name);
				if (state == null)
					throw new InternalError('missing module "$name"');
				var canonical = candidate.canonicalOf(name);
				if (canonical != null)
					for (use in canonical.namespaceUses)
						namespaceUses.push(use);
			}
			var lint = context.session != null ? programLintFacts(candidate, frontend.moduleNames) : {
				unboundLocals: typed.unboundLocals,
				nonExceptionThrows: typed.nonExceptionThrows,
				lambdaTrailingValues: typed.lambdaTrailingValues,
				typedefMutations: typed.typedefMutations,
				discardedResults: typed.discardedResults,
				unclosedDisposables: typed.unclosedDisposables,
				mutexDeferReleases: typed.mutexDeferReleases
			};
			return {
				moduleNames: frontend.moduleNames,
				retyped: frontend.retyped,
				diagnosticModules: diagnosticModules,
				elapsedMs: Clock.unixTime() * 1000.0 - startedAt,
				unboundLocals: lint.unboundLocals,
				nonExceptionThrows: lint.nonExceptionThrows,
				lambdaTrailingValues: lint.lambdaTrailingValues,
				typedefMutations: lint.typedefMutations,
				discardedResults: lint.discardedResults,
				unclosedDisposables: lint.unclosedDisposables,
				mutexDeferReleases: lint.mutexDeferReleases,
				moduleNamespaceUses: namespaceUses,
				checkedBodies: [for (body in frontend.checkedBodies) body.typed],
				frontendTypedFunctions: context.frontendTypedFunctions,
				storedModulesRestored: candidate.storedModules.restoredReport(),
				impliedModules: context.runtimeModules.concat([SharedHelperModule.NAME])
			};
		} catch (error:Exception) {
			// What the analysis wrote to the session's database and no commit took is undone at once, so the compiler's state reads
			// as it was taken.
			if (error is KeptFailure)
				throw error;
			compiler.state.undoUntaken();
			if (allowRestart && (error is compiler.syntax.AstBody.BodyRequired))
				return run(false);
			if (error is compiler.core.CancellationError)
				throw error;
			var failedDiagnostics:Map<String, Array<Diagnostic>> = [];
			for (name => state in candidate.modules)
				failedDiagnostics.set(name, state.diagnostics.copy());
			for (name => diagnostics in failedDiagnostics) {
				var state = compiler.writableModule(name);
				if (state != null)
					state.diagnostics = diagnostics;
			}
			// A typing that recovered from failed bodies indexed the ones that typed (`FrontendCompilation.indexRecoveredTyping`):
			// a module the failed candidate parsed keeps that index as its recovered state, which the editor reads until the
			// next analysis, so it need not guess from syntax.
			if (error is TypingFailure) {
				var failure:TypingFailure = cast error;
				for (name => candidateState in candidate.modules) {
					var state = compiler.modules.get(name),
						ast = candidateState.ast;
					if (failure.indexedModules.exists(name) && state != null && state.ast == null && ast != null
						&& candidateState.semanticModel != null
						&& candidateState.revision == state.revision) {
						state.recoveredAst = ast;
						state.recoveredTokens = candidateState.tokens;
						state.recoveredSemanticModel = candidateState.semanticModel;
					}
				}
			}
			throw error;
		}
	}

	/**
	 * Interactive editor fast paths over an already-warm `SemanticProgram`:
	 * 1. No-op when zero program modules are dirty and the requested entry/roots are already current.
	 * 2. Single-file body-only retype when exactly one module in `programNames.moduleOrder` changed and only
	 *    non-inline, explicitly-typed function/method bodies differ. Types only those changed bodies directly with
	 *    `BodyTyper` against the existing `SemanticProgram`, leaving all unchanged modules and the warm
	 *    `SemanticProgram` intact. Any structural/signature/import/dependency/syntax change returns null and falls
	 *    back cleanly to the full frontend pass.
	 */
	function tryFastAnalysis(snapshot:SessionState, startedAt:Float):Null<AnalysisResult> {
		if (lowers || describesDeclarations)
			return null;
		if (!indexSemantics) {
			if (!fastCheck)
				return null;
		} else if (requireEntry || readsBodies)
			return null;
		if (compiler.options.checkReuse || compiler.options.reverseTypingOrder || compiler.options.lambdaTrailingValues)
			return null;
		var semantic = snapshot.semanticProgram;
		if (semantic == null || semantic.isLazy)
			return null;
		// A module whose bodies were left for later is typed once it is asked for.
		if (asksDeferred(snapshot))
			return null;
		if (!semantic.sameTolerance(tolerateUnresolved))
			return null;
		var keepsFailures = this.keepsFailures();
		if (!keepsFailures && semantic.tolerated != null && semantic.tolerated.length > 0)
			return null;
		var typedDeclarations = snapshot.typedDeclarations;
		var lastTyped = snapshot.lastTypedProgram;
		if (typedDeclarations == null || lastTyped == null || snapshot.lastProgramFacts == null)
			return null;
		if (snapshot.moduleSetChanges.length > 0 || !Maps.isEmpty(snapshot.removedModules))
			return null;
		if (snapshot.declarationFacts.declarationsChangedAt > snapshot.semanticProgramAt)
			return null;
		var programNames = snapshot.programNames.kept(0);
		if (programNames == null || programNames.moduleOrder.length == 0)
			return null;

		var inProgram = membership(programNames.moduleOrder);
		var dirtyStates:Array<ModuleState> = [];
		for (name in programNames.moduleOrder) {
			var state = snapshot.modules.get(name);
			if (state == null || ModuleReachability.isPlaceholder(state))
				return null;
			if (!bodyLoading.serves(state))
				return null;
			var isDirty = state.ast == null || state.revision != state.lastGoodRevision;
			// An editor's analysis left bodies that failed: any other analysis finds their errors by typing them again.
			if (!keepsFailures && state.failedBodies != null)
				return null;
			if (isDirty) {
				dirtyStates.push(state);
				if (dirtyStates.length > (keepsFailures ? MAX_FAST_MODULES : 1))
					return null;
			} else if (keepsFailures ? hasStaleErrors(state) : hasErrors(state))
				return null;
		}
		if (entryModule != ModuleReachability.NO_ENTRY) {
			if (!inProgram(entryModule))
				return null;
			if (requireEntry) {
				var entryState = snapshot.modules.get(entryModule),
					entryAst = entryState == null ? null : (entryState.ast ?? entryState.lastGoodAst);
				if (entryAst == null || ModuleOutline.entryPointOf(entryModule, entryAst) == null)
					return null;
			}
		}
		for (root in roots)
			if (!inProgram(root))
				return null;
		for (root in compiler.rootModules)
			if (!inProgram(root))
				return null;

		var result:Null<AnalysisResult> = null;
		if (dirtyStates.length == 0)
			result = tryNoOpFastPath(snapshot, programNames, startedAt);
		// Each module is kept as it is typed: one that leaves the fast path leaves those before it typed for the full analysis.
		var allowMemberPatch = dirtyStates.length == 1;
		for (dirtyState in dirtyStates) {
			result = trySingleFileEdit(snapshot, programNames, semantic, typedDeclarations, dirtyState,
				startedAt, inProgram, allowMemberPatch);
			if (result == null)
				return null;
		}
		if (result != null && keepsFailures) {
			var errors = programErrors(snapshot, programNames.moduleOrder);
			if (errors.length > 0)
				throw new KeptFailure(errors, programNames.moduleOrder.copy());
		}
		return result;
	}

	/** Whether a requested module still needs parsing or typing before the fast path can serve it. */
	function asksDeferred(snapshot:SessionState):Bool {
		function deferred(name:String):Bool {
			var state = snapshot.modules.get(name);
			return state != null && state.hasDeferredWork();
		}
		for (name in [entryModule].concat(roots).concat(compiler.rootModules))
			if (deferred(name))
				return true;
		var indexed = indexedBodyModules;
		if (indexed != null)
			for (name in indexed.keys())
				if (deferred(name))
					return true;
		return false;
	}

	/**
	 * Whether this is an editor's analysis, whose failure in bodies leaves the program kept (`FailedBodies`): the errors of the
	 * modules not edited stand, and those of an edited one are found again.
	 */
	function keepsFailures():Bool
		return keepsFailedBodies || (tolerateUnresolved && indexSemantics);

	/** The errors standing in the modules `names`, in their order. */
	static function programErrors(snapshot:SessionState, names:Array<String>):Array<Diagnostic> {
		var errors:Array<Diagnostic> = [];
		for (name in names) {
			var state = snapshot.modules.get(name);
			if (state != null)
				for (diagnostic in state.diagnostics)
					if (FailedBodies.isError(diagnostic) && !tolerates(snapshot, diagnostic))
						errors.push(diagnostic);
		}
		return errors;
	}

	/** Whether the analysis goes on past `diagnostic`, an unknown name (`SemanticProgram.tolerated`), rather than failing with it. */
	static function tolerates(snapshot:SessionState, diagnostic:Diagnostic):Bool {
		var semantic = snapshot.semanticProgram, tolerated = semantic == null ? null : semantic.tolerated;
		if (tolerated == null)
			return false;
		for (known in tolerated)
			if (known.message == diagnostic.message && known.span.start == diagnostic.span.start
				&& known.span.file.path == diagnostic.span.file.path)
				return true;
		return false;
	}

	/** Whether `state` has an error that a check after typing found (`NoGcCheck`): only the full analysis finds it again. */
	static function hasStaleErrors(state:ModuleState):Bool {
		for (diagnostic in state.diagnostics)
			if (diagnostic.code == DiagnosticCode.NO_GC_ALLOCATION && FailedBodies.isError(diagnostic))
				return true;
		return false;
	}

	/**
	 * Whether `state` has an error, which only the full analysis clears. Its warnings stand while it is unchanged: the module
	 * keeps them, and whoever reports them reads them there (`Compiler.warnings`), so they leave the fast paths open.
	 */
	static function hasErrors(state:ModuleState):Bool {
		for (diagnostic in state.diagnostics)
			if (diagnostic.severity.match(Error))
				return true;
		return false;
	}

	function tryNoOpFastPath(snapshot:SessionState, programNames:ProgramNames, startedAt:Float):Null<AnalysisResult> {
		// Ensure requested entry/roots (and any requested indexed body modules) have current semantic models and no released build-cache units.
		var checkModules:Array<String> = entryModule == ModuleReachability.NO_ENTRY ? [] : [entryModule];
		for (root in roots)
			checkModules.push(root);
		var requestedBodies = indexedBodyModules;
		if (requestedBodies != null)
			for (name in requestedBodies.keys())
				checkModules.push(name);
		for (name in checkModules) {
			var state = snapshot.modules.get(name);
			if (state == null || (indexSemantics && state.semanticModel == null)
				|| (!keepsFailures() && hasErrors(state)))
				return null;
			if ((indexSemantics || (readsBodies && (requestedBodies == null || requestedBodies.exists(name))))
				&& hasReleasedUnits(state, readsBodies))
				return null;
			if (indexSemantics && (requestedBodies == null || requestedBodies.exists(name))
				&& state.hasUnindexedBodies())
				return null;
		}
		if (PeakProbe.on())
			PeakProbe.mark("lsp-fast-noop", entryModule);
		var lint = programLintFacts(snapshot, programNames.moduleOrder);
		return {
			moduleNames: programNames.moduleOrder.copy(),
			retyped: [],
			diagnosticModules: [],
			elapsedMs: Clock.unixTime() * 1000.0 - startedAt,
			unboundLocals: lint.unboundLocals,
			nonExceptionThrows: lint.nonExceptionThrows,
			lambdaTrailingValues: lint.lambdaTrailingValues,
			typedefMutations: lint.typedefMutations,
			discardedResults: lint.discardedResults,
			unclosedDisposables: lint.unclosedDisposables,
			mutexDeferReleases: lint.mutexDeferReleases,
			moduleNamespaceUses: [],
			checkedBodies: [],
			frontendTypedFunctions: 0,
			storedModulesRestored: snapshot.storedModules.restoredReport()
		};
	}

	/** A few membership checks need no table. Build one only when a large set is queried repeatedly. */
	static function membership(names:Array<String>):(String) -> Bool {
		var index:Null<Map<String, Bool>> = null;
		var searches = 0;
		return name -> {
			var known = index;
			if (known != null) return known.exists(name);
			if (names.length < 16 || ++searches < 8) return names.contains(name);
			var built:Map<String, Bool> = [for (n in names) n => true];
			index = built;
			return built.exists(name);
		};
	}

	function trySingleFileEdit(snapshot:SessionState, programNames:ProgramNames,
			semantic:SemanticProgram, typedDeclarations:TypedDeclarations,
			dirtyState:ModuleState, startedAt:Float, inProgram:(String) -> Bool,
			allowMemberPatch:Bool):Null<AnalysisResult> {
		var oldAst = dirtyState.lastGoodAst,
			oldModel = dirtyState.lastGoodSemanticModel;
		if (oldAst == null || (indexSemantics && oldModel == null) || dirtyState.packageCode
			|| snapshot.canonicalOf(dirtyState.name) == null)
			return null;
		if (hasReleasedUnits(dirtyState, readsBodies))
			return null;
		if (token != null)
			token.check();

		var context = new CompilationContext(compiler, snapshot, indexSemantics, requireEntry, lowers,
			tolerateUnresolved, indexedBodyModules, repairsSyntax, readsBodies);
		var writable = dirtyState.copy();
		writable.diagnostics = [];
		try
			context.moduleAnalyzer.parse(writable)
		catch (_:CompileError) {
			// Syntax error or conditional-compilation error: fall back cleanly to the normal path for recovery.
			return null;
		}
		if (token != null)
			token.check();
		var newAst = writable.ast,
			newModel = writable.semanticModel;
		if (newAst == null || (indexSemantics && newModel == null))
			return null;
		// A check's program is not kept as the parser repaired it (`FrontendTypingPhase.requireKeepable`).
		if (keepsFailedBodies && writable.syntaxRepairs.length > 0)
			return null;
		if (!sameLeftOut(dirtyState.leftOut, writable.leftOut))
			return null;
		// An editor's program is as it was when the body names a module it already has; a build orders its modules by them.
		var keepsFailures = this.keepsFailures();
		var previousDependency = membership(dirtyState.dependencies);
		for (name in writable.dependencies)
			if (!previousDependency(name) && !(keepsFailures && inProgram(name)))
				return null;

		if (PeakProbe.on())
			PeakProbe.mark("fast-parse-done", dirtyState.name);
		var again:Null<Map<String, Bool>> = keepsFailures ? bodiesTypedAgain(semantic, dirtyState) : [];
		if (again == null) return null;
		if (!sameModuleScope(oldAst, newAst)) return null;
		var edit = new SingleFileEdit(new CheckedModule(dirtyState, writable, newAst));
		var targets = diffBodyOnly(dirtyState.name, oldAst, newAst, snapshot.purity, again);
		var patch:Null<MemberPatch> = null;
		var previousTypes = semantic.declarations.types;
		defer {
			if (patch != null && patch.started) {
				if (patch.changes != null) patch.changes.rollback();
				semantic.fastDeclarationKeys = null;
				cleanupTypingBindings(semantic, null, previousTypes);
				snapshot.queries.rollBack(snapshot.committed, true);
			}
		}
		try {
			if (targets != null) {
				// If the file had prior diagnostics and only whitespace/comments changed, let the normal path re-verify. So with syntax the
				// parser repaired, which no body typed here fails.
				if (!keepsFailures && targets.length == 0
					&& (dirtyState.diagnostics.length > 0 || writable.syntaxRepairs.length > 0))
					return null;
				if (PeakProbe.on())
					PeakProbe.mark("fast-diff-done", "targets=" + targets.length);

				var pending = [for (target in targets) if (!relocate(edit.dirty, target, false)) target];
				canonicalize(context, programNames, edit.dirty, pending);
			} else {
				if (!allowMemberPatch || !keepsFailures || !indexSemantics || compiler.publicationPersistence().tracking
					|| writable.syntaxRepairs.length > 0 || semantic.toleratesInDeclarations()
					|| semantic.declarations.revision != semantic.declarationsRevision || oldModel == null
					|| newModel == null
					|| dirtyState.source.text.contains("@:noGc") || writable.source.text.contains("@:noGc"))
					return null;
				var diff = diffClassMembersOnly(dirtyState.name, oldAst, newAst, snapshot.purity, again);
				if (diff == null) return null;
				patch = new MemberPatch(snapshot.declarationFacts);
				if (!prepareMembers(context, programNames, semantic, edit, patch, diff, oldAst)) return null;
			}
			// Preserve inferred field types & signatures for unchanged declarations in this module.
			if (indexSemantics && oldModel != null && newModel != null) {
				for (key => type in oldModel.index.inferredFieldTypes)
					newModel.index.inferredFieldTypes.set(key, type);
				for (key => sig in oldModel.index.inferredSignatures)
					newModel.index.inferredSignatures.set(key, sig);
			}

			if (patch != null || edit.dirty.targets.length > 0) {
				if (!typeEdit(context, programNames, semantic, typedDeclarations, edit, patch, previousTypes))
					return null;
				if (writable.syntaxRepairs.length > 0) edit.errors = writable.syntaxRepairs.concat(edit.errors);
				if (keepsFailures) {
					context.moduleAnalyzer.suggestImports(edit.errors.concat(edit.tolerated));
					if (patch != null)
						for (d in edit.errors.concat(edit.tolerated))
							if (!edit.modules.any(m -> m.writable.source.path == d.span.file.path)) return null;
				}
			}
		} catch (error:Exception) {
			if (error is compiler.core.CancellationError) throw error;
			return null;
		}

		for (m in edit.modules) {
			var state = m.writable;
			var diagnostics = state.parseWarnings.copy();
			for (warnings in state.typingWarnings)
				for (w in warnings) diagnostics.push(w);
			for (d in edit.tolerated)
				if (patch == null || d.span.file.path == state.source.path) diagnostics.push(d);
			if (patch == null && m.targets.length == 0) {
				diagnostics = diagnostics.concat(state.syntaxRepairs);
			} else if (keepsFailures) {
				for (d in edit.errors)
					if ((patch == null || d.span.file.path == state.source.path) && diagnostics.indexOf(d) < 0)
						diagnostics.push(d);
				if (!keepBodies(m, diagnostics)) return null;
			} else if (edit.errors.length > 0) {
				context.moduleAnalyzer.suggestImports(edit.errors);
				var live = compiler.modules.get(state.name);
				if (live != null) {
					live.diagnostics = diagnostics.concat(edit.errors);
					if (indexSemantics && newModel != null) {
						indexModule(context, m, true);
						live.recoveredAst = newAst;
						live.recoveredTokens = writable.tokens;
						live.recoveredSemanticModel = newModel;
					}
				}
				if (readsBodies) throw new TypingFailure(edit.errors, m.typed, [], [], [], [], [], [], m.partial);
				throw new CompileError(edit.errors[0], edit.errors.slice(1));
			}
			state.diagnostics = diagnostics;
		}

		if (keepsFailures && (patch != null || edit.dirty.targets.length > 0)) {
			var selected:Map<String, Bool> = [];
			for (m in edit.modules) for (t in m.targets) selected.set(t.canonicalName, true);
			replaceTolerated(semantic, selected, edit.tolerated, edit.toleratedIn);
		}
		var retypedNames = edit.retyped, typedCount = edit.typedCount;
		if (patch != null) {
			commitMembers(snapshot, edit, patch);
			for (m in edit.modules) {
				if (m != edit.dirty) FrontendTypingPhase.resetSemanticModel(m.writable, m.ast);
				snapshot.modules.set(m.writable.name, m.writable);
			}
			snapshot.semanticWorkspace.invalidateResolutionCache();
		} else {
			// Body edits do not advance declaration queries. Until the next patch their stored reads may be stale.
			snapshot.recordFastBodyRetyped(dirtyState.name, retypedNames);
			// The functions typed here are no program's: a type kept for one would keep its syntax as long as the index.
			var declared = semantic.declarations.declaredTypes;
			for (m in edit.modules)
				for (target in m.targets)
					declared.forgetFunction(target.fn);
		}
		var diagnosticModules:Array<String> = [];
		for (m in edit.modules) {
			indexModule(context, m, false);
			m.writable.commitLastGood();
			if (patch == null) snapshot.modules.set(m.writable.name, m.writable);
			var before = m.previous.diagnostics, after = m.writable.diagnostics;
			if ((before.length > 0 || after.length > 0)
				&& diagnosticFingerprint(before) != diagnosticFingerprint(after))
				diagnosticModules.push(m.writable.name);
		}
		retireFastSupersededSource(snapshot, dirtyState.name, compiler.CompilerBase.programSource(oldAst),
			writable.source);

		if (PeakProbe.on())
			PeakProbe.mark(patch == null ? "lsp-fast-body" : "lsp-fast-member", dirtyState.name + " typed=" + typedCount
				+ " ms=" + Math.round(Clock.unixTime() * 1000.0 - startedAt));
		return {
			moduleNames: programNames.moduleOrder.copy(),
			retyped: retypedNames,
			diagnosticModules: diagnosticModules,
			elapsedMs: Clock.unixTime() * 1000.0 - startedAt,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: [],
			typedefMutations: [],
			discardedResults: [],
			unclosedDisposables: [],
			mutexDeferReleases: [],
			moduleNamespaceUses: [],
			checkedBodies: [],
			frontendTypedFunctions: typedCount,
			storedModulesRestored: snapshot.storedModules.restoredReport()
		};
	}

	static function canonicalize(context:CompilationContext, programNames:ProgramNames, m:CheckedModule,
			retypeTargets:Array<FastBodyTarget>):Void {
		if (retypeTargets.length == 0) return;
		var newAst = m.ast, writable = m.writable;
		var index = programNames.index(),
			packageName = newAst.packageName,
			scope = new ModuleScope(writable.name, newAst,
				SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(newAst.imports),
				programNames.otherNameTargets),
				packageName == null ? null : index.visibleTypes(packageName), writable.leftOut, programNames,
				index);
		var bodyBuilder = new AstBodyBuilder();
		for (target in retypeTargets) {
			var classDecl = target.classDecl;
			var canonical = ModuleCanonicalizer.canonicalFunction(target.fn, writable.name, scope.locals,
				target.owner == null ? null : target.canonicalName,
				classDecl == null ? scope.aliases : scope.ofClass(classDecl), bodyBuilder);
			if (target.owner != null)
				canonical = AstFunctions.withName(canonical, target.fn.name);

			target.fn = canonical;
			m.targets.push(target);
		}
	}

	static function relocate(m:CheckedModule, target:FastBodyTarget, member:Bool):Bool {
		var writable = m.writable, oldFile = target.oldFile;
		if (target.bodyChanged || target.shiftDelta == 0 || oldFile == null) return false;
		var unit = writable.units.all.get(target.canonicalName), fn = unit?.typed;
		if (unit == null || fn == null || fn.body == null || fn.releasedReaches != null || unit.lintFacts != null
			|| fn.span.file.path != oldFile.path || fn.span.start + target.shiftDelta != target.fn.span.start)
			return false;
		var functions = [fn];
		for (name => owned in writable.units.all) {
			var lambda = owned.typed;
			if (lambda == null || lambda.origin != target.canonicalName || name == target.canonicalName) continue;
			if (!member && (owned.lintFacts != null || lambda.body == null || lambda.releasedReaches != null))
				return false;
			if (lambda.body != null && lambda.releasedReaches == null) functions.push(lambda);
		}
		for (original in functions) {
			var shifted = shiftTypedFunction(original, oldFile, writable.source, target.shiftDelta);
			var previous = writable.units.all.get(original.name);
			writable.units.setTyped(shifted.name, shifted, writable.revision, previous?.openedStructures,
				previous?.enumSpecializations);
			m.typed.push(shifted);
		}
		var warnings = writable.typingWarnings.get(target.canonicalName);
		if (warnings != null && warnings.length > 0)
			writable.typingWarnings.set(target.canonicalName,
				[for (w in warnings) shiftDiagnostic(w, oldFile, writable.source, target.shiftDelta)]);
		return true;
	}

	function indexModule(context:CompilationContext, m:CheckedModule, recovered:Bool):Void {
		var writable = m.writable, newModel = writable.semanticModel, snapshot = context.state;
		// Selective indexing leaves untouched bodies for the editor to request on demand.
		if (indexSemantics && newModel != null) {
			newModel.index.indexTypeReferences(snapshot.semanticWorkspace.resolveTypeSymbolId, token);
			var indexedNow:Map<String, Bool> = [];
			var selected:Map<String, Bool> = [];
			if (recovered) for (t in m.targets) selected.set(t.canonicalName, true);
			var indexAllBodies = indexedBodyModules == null || (recovered && indexedBodyModules.exists(writable.name));
			for (fn in m.typed.concat(m.partial)) {
				newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
					snapshot.semanticWorkspace.resolveEnumCaseId, token);
				indexedNow.set(fn.name, true);
			}
			if (!recovered) writable.clearUnindexedBodies();
			for (name => unit in writable.units.all) {
				var fn = unit.typed;
				if (fn == null || indexedNow.exists(name))
					continue;
				if (recovered && (fn.releasedReaches != null
					|| FrontendTypingPhase.selectedOrigin(fn, selected, writable.units, 0))) continue;
				if (indexAllBodies)
					newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
						snapshot.semanticWorkspace.resolveEnumCaseId, token);
				else if (!recovered && context.session != null)
					context.session.moduleRecord(writable).markUnindexedBody(name);
			}
		} else {
			// Stamp untouched functions at writable.revision so on-demand `EditorModels.typingOf` keeps reading them.
			var untouched = [
				for (name => unit in writable.units.all)
					if (unit.typed != null && unit.typedAt != writable.revision) name
			];
			for (name in untouched) {
				var unit = writable.units.all.get(name);
				if (unit != null && unit.typed != null)
					writable.units.setTyped(name, unit.typed, writable.revision, unit.openedStructures,
						unit.enumSpecializations);
			}
		}
	}

	static function keepBodies(m:CheckedModule, diagnostics:Array<Diagnostic>):Bool {
		var writable = m.writable;
		writable.failedBodies = FailedBodies.inModule(writable, diagnostics);
		if (writable.failedBodies == null) return false;
		if (Maps.isEmpty(writable.failedBodies)) writable.failedBodies = null;
		for (fn in m.partial) {
			if (fn.origin == null) removeOwnedLambdas(writable, fn.name);
			writable.units.setTyped(fn.name, fn, writable.revision);
		}
		for (target in m.targets) {
			var name = target.canonicalName;
			var unit = writable.units.all.get(name);
			if (unit != null && unit.typedAt != writable.revision) {
				removeOwnedLambdas(writable, name);
				writable.units.removeFunction(name);
			}
		}

		return true;
	}

	function typeEdit(context:CompilationContext, programNames:ProgramNames, semantic:SemanticProgram,
			typedDeclarations:TypedDeclarations, edit:SingleFileEdit, patch:Null<MemberPatch>,
			previousTypes:compiler.types.DeclarationTypes):Bool {
		var snapshot = context.state, facts = snapshot.declarationFacts;
		var typingSession = new TypingSession(context.natives.signatures(), snapshot.genericSpecializations.copy(),
			context.nativeLayoutTarget());
		typingSession.recordsLambdaTrailingValues = context.options.lambdaTrailingValues;
		typingSession.nullSafety.rules = context.options.nullSafety;
		typingSession.keepsCheckedBodies = true;
		typingSession.keepsPartialBodies = true;
		typingSession.recordsUnitLintFacts = context.session != null;

		defer cleanupTypingBindings(semantic, typingSession, previousTypes);
		typingSession.skipValidatedSpecialization = (_, name) -> {
			var id = facts.existing(FactAspect.Unit, name);
			return id >= 0 && (patch == null || !patch.affected.exists(id)) && facts.unitRecord(id) != null;
		};
		var bodyTyper = BodyTyper.fromSession(typingSession);
		var cachedKeys = FrontendTypingPhase.editDeclarationKeys(snapshot, programNames, semantic);
		for (m in edit.modules)
			if (patch == null || m != edit.dirty)
				for (target in m.targets) cachedKeys.registerKnown(target.fn, target.canonicalName, false);
		var tolerate = patch != null || tolerateUnresolved;
		semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
		semantic.declarations.tolerateUnresolvedReadOnly = false;
		semantic.declarations.bindTolerated(tolerate ? edit.tolerated : null, tolerate ? edit.toleratedIn : null);
		if (patch != null) semantic.declarations.bindReads(patch.reads);
		typingSession.bindSemantic(semantic, bodyTyper.defaultValueType, null, null, false, cachedKeys);
		typingSession.bindNominalDeclarations();
		typingSession.noReturnFunctions = snapshot.purity.noReturn;
		typingSession.usePureFunctions(snapshot.purity.pure, () -> snapshot.purity.currentTables(), false);

		var declTypes = typingSession.types;
		if (declTypes != null && !Maps.isEmpty(programNames.inferredDeclarations))
			FrontendTypingPhase.seedEditTypes(snapshot, programNames, semantic, typedDeclarations, declTypes);
		if (PeakProbe.on()) PeakProbe.mark("fast-bind-done", "targets=" + edit.dirty.targets.length);
		if (patch != null && !checkMembers(patch, edit.dirty.writable, typingSession, bodyTyper)) return false;
		for (m in edit.modules)
			if (patch == null || m != edit.dirty)
				for (t in m.targets)
					if (t.bodyChanged && snapshot.purity.pure.exists(t.canonicalName)
						&& (!keepsFailures() || !typingSession.functionIsPure(t.fn, t.canonicalName))) return false;
		for (m in edit.modules) typeTargets(m, edit, typingSession, bodyTyper);
		edit.errors = typingSession.takeRecoveredErrors();
		if (edit.errors.length > 0) for (fn in typingSession.typePartialBodies()) {
			var owner = edit.owners.get(fn.name) ?? (fn.origin == null ? null : edit.owners.get(fn.origin));
			for (m in edit.modules)
				if (patch == null || owner == m.writable.name) m.partial.push(fn);
		}
		if (PeakProbe.on()) PeakProbe.mark("fast-type-done", "typed=" + edit.typedCount);
		// Only a full frontend can infer a signature no module kept.
		return declTypes == null || !declTypes.unanswered;
	}

	function typeTargets(m:CheckedModule, edit:SingleFileEdit, typingSession:TypingSession, bodyTyper:BodyTyper):Void {
		var writable = m.writable, lintRecords = new UnitRecords(), first = m.typed.length;
		for (target in m.targets) {
			token?.check();
			edit.owners.set(target.canonicalName, writable.name);
			var mark = typingSession.checkpoint(), unitOut = typingSession.beginUnit();
			try {
				var typedFn = bodyTyper.typeFunction(target.fn, target.owner, target.isStatic);
				typingSession.endUnit(unitOut);

				unitOut.records.mergeLintFactsInto(lintRecords);
				edit.typedCount++;
				m.typed.push(typedFn);
				if (target.bodyChanged) edit.retyped.push(target.canonicalName);
				var previous = writable.units.all.get(typedFn.name);
				var pending = target.bodyChanged || previous?.ir == null;
				removeOwnedLambdas(writable, target.canonicalName);
				writable.units.setTyped(typedFn.name, typedFn, writable.revision, previous?.openedStructures,
					previous?.enumSpecializations);
				if (pending) writable.units.setIrPending(typedFn.name, true);
				var warnings = typedFn.warnings?.copy() ?? [];
				var closures = unitOut.closureConversion;
				for (i in 0...closures.generatedFunctionCount()) {
					var gen = closures.generatedFunction(i);
					m.typed.push(gen);
					edit.owners.set(gen.name, writable.name);
					writable.units.setTyped(gen.name, gen, writable.revision);
					writable.units.setIrPending(gen.name, true);
					if (gen.warnings != null) for (w in gen.warnings) warnings.push(w);
				}
				if (warnings.length > 0) writable.typingWarnings.set(target.canonicalName, warnings);
				else writable.typingWarnings.remove(target.canonicalName);
			} catch (error:CompileError) typingSession.recover(mark, error);
		}
		if (typingSession.recordsUnitLintFacts) {
			var lint = lintRecords.lintFacts().byUnit();
			for (i in first...m.typed.length) {
				var fn = m.typed[i];
				if (fn.releasedReaches == null) writable.units.setLintFacts(fn.name, lint.get(fn.name));
			}
		}
	}

	function checkMembers(patch:MemberPatch, writable:ModuleState, typingSession:TypingSession,
			bodyTyper:BodyTyper):Bool {
		for (entry in patch.fields) {
			token?.check();
			var cls = entry.cls, astField = entry.field;
			var isGeneric = cls.typeParameters.length > 0;
			var subst = isGeneric && !astField.isStatic
				? BodyTyper.declarationTypeSubstitutions(cls.name, cls.typeParameters)
				: typingSession.representation.erasedNominalSubstitutions(cls.name);
			var fieldType = typingSession.types == null ? null : typingSession.types.fieldType(cls.name, astField,
				subst);

			if (fieldType == null) return false;
			var initUnit = UnitKind.initializer(cls.name, astField.name);
			var bodyCtx = bodyTyper.enterBody(initUnit, subst, cls.name);
			bodyCtx.memberInitializer = !astField.isStatic;
			var initScope = new Scope();
			if (!astField.isStatic)
				initScope.defineReceiver(typingSession.representation.receiverType(cls.name, subst),
					astField.span);

			defer bodyTyper.leaveBody(bodyCtx);
			bodyTyper.typeFieldInitializer(astField, initScope, fieldType,
				astField.isStatic
				? 'static field "${cls.name}.${astField.name}"' : 'field "${cls.name}.${astField.name}"');
			if (bodyCtx.warnings.length > 0)
				writable.typingWarnings.set(initUnit, bodyCtx.warnings);
			else
				writable.typingWarnings.remove(initUnit);
		}
		// Check affected unchanged generic methods on dirtyState (e.g., Holder<T>.new / Holder<T>.map) in their own type parameters.
		for (gc in patch.genericChecks) {
			if (token != null)
				token.check();
			var mark = typingSession.checkpoint();
			try {
				var body = bodyTyper.genericInstantiation.genericBody(gc.fn, gc.owner, gc.isStatic, !gc.isStatic);
				typingSession.recordCheckUnit(gc.key, body.reads);
				body.requireTyped();
				body.check(bodyTyper, typingSession);
			} catch (error:CompileError)
				typingSession.recover(mark, error);
		}

		return true;
	}

	static function addUnitTo(table:Map<String, Map<String, Bool>>, modName:String, unitName:String):Void {
		var bucket = table.get(modName);
		if (bucket == null) {
			bucket = [];
			table.set(modName, bucket);
		}
		bucket.set(unitName, true);
	}

	function prepareMembers(context:CompilationContext, programNames:ProgramNames, semantic:SemanticProgram,
			edit:SingleFileEdit, patch:MemberPatch, diff:ClassMemberDiff, oldAst:AstProgram):Bool {
		var dirtyState = edit.dirty.previous, writable = edit.dirty.writable, newAst = edit.dirty.ast;
		var snapshot = context.state, facts = snapshot.declarationFacts;
		var index = programNames.index(),
			packageName = newAst.packageName,
			importedTypes = SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(newAst.imports),
				programNames.otherNameTargets),
			packageTypes = packageName == null ? null : index.visibleTypes(packageName),
			aliasRevision = snapshot.lastBuild.aliasUniverseRevision;
		var built = SemanticAssembly.canonicalizeSingleModule(dirtyState.name, newAst, importedTypes, packageTypes,
			writable.leftOut, writable.revision, programNames, index, aliasRevision);
		if (built.classes.length != oldAst.classes.length)
			return false;

		var patches:Array<{index:Int, prev:AstClass, next:AstClass, raw:AstClass}> = [];
		for (cls in built.classes) {
			var pos = semantic.classPosition(cls.name);
			if (pos == null)
				return false;
			var prev = semantic.program.classes[pos];
			var next = AccessorSignatures.classWithPropertyTypes(cls);
			if (prev.name != next.name || !CanonicalDigest.sameClassHeaders(prev, next))
				return false;
			patches.push({index: pos, prev: prev, next: next, raw: cls});
			for (field in next.fields)
				if (field.initializer != null && diff.changedFields.exists(next.name + "." + field.name))
					patch.fields.push({cls: next, field: field});
		}
		if (patches.length == 0)
			return false;

		var dirtyId = snapshot.inputs.moduleId(dirtyState.name);
		var previousCanonical = snapshot.canonicalModules.kept(dirtyId);
		var beforePrints = facts.prints.of(dirtyState.name) ?? facts.prints.validationOf(dirtyState.name);
		if (previousCanonical == null || beforePrints == null)
			return false;
		var sameScope = previousCanonical.scope == built.scope && previousCanonical.aliasRevision == aliasRevision;

		var aliasSlot = snapshot.aliasUniverse.slotFor(0);
		var aliasRead = compiler.query.QueryKind.QueryRead.of(snapshot.aliasUniverse.index, aliasSlot);
		var canonicalReads = [aliasRead];
		if (snapshot.inputs.sources.peek(dirtyId) != null)
			canonicalReads.push(compiler.query.QueryKind.QueryRead.of(snapshot.inputs.sources.index, dirtyId));
		var printReads = [
			compiler.query.QueryKind.QueryRead.of(snapshot.canonicalModules.index,
				snapshot.canonicalModules.slotFor(dirtyId))
		];
		if (snapshot.inputs.sources.peek(dirtyId) != null)
			printReads.push(compiler.query.QueryKind.QueryRead.of(snapshot.inputs.sources.index, dirtyId));

		var changePointBefore = facts.changePoint();

		patch.started = true;
		facts.beginBuild(false);
		snapshot.canonicalModules.put(snapshot.queries, dirtyId, built, canonicalReads);
		var printsUpdate = DeclarationPrints.update(facts, beforePrints, built.contribution(), sameScope,
			writable.source);
		facts.prints.set(dirtyState.name, printsUpdate.prints, printReads);
		var affectedIds = facts.unitsReading(changePointBefore);
		if (affectedIds == null)
			return false;

		var checkedModules = [dirtyState.name];
		var checkedSet:Map<String, Bool> = [dirtyState.name => true];
		for (root in [entryModule].concat(roots))
			if (root != ModuleReachability.NO_ENTRY && !checkedSet.exists(root)) {
				checkedModules.push(root);
				checkedSet.set(root, true);
			}

		var checkedAffectedByModule:Map<String, Map<String, Bool>> = [];
		for (id in affectedIds) {
			patch.affected.set(id, true);
			var record = facts.unitRecord(id);
			if (record == null)
				continue;
			var unitName = facts.name(id);
			switch UnitKind.of(unitName) {
				case Declaration:
					if (record.module != dirtyState.name) return false;
				case OwnerSpecialization | Specialization:
				// Leave specialization records at their prior revision so full builds re-check if needed;
				// `patch.affected` ensures `skipValidatedSpecialization` will not skip them here.
				case _:
					if (checkedSet.exists(record.module))
						addUnitTo(checkedAffectedByModule, record.module, unitName);
					else {
						// When only new fields were added (no existing field/method removed or modified),
						// skip closed-module units that only appeared transitively via a shifted generic
						// method's line number (`onlyPlaced`) without any direct changed read.
						var deferUnit = !diff.onlyAddedFields;
						if (!deferUnit) {
							var modState = snapshot.modules.get(record.module);
							if (modState != null && modState.failedBodies != null)
								deferUnit = true;
							else
								for (r in record.reads)
									if (facts.changedAfter(r, changePointBefore)) {
										deferUnit = true;
										break;
									}
						}
						if (deferUnit)
							addUnitTo(patch.deferred, record.module, unitName);
					}
			}
		}
		for (modName => units in snapshot.fastBodyRetypedUnits)
			for (unitName in units.keys())
				if (checkedSet.exists(modName))
					addUnitTo(checkedAffectedByModule, modName, unitName);
				else
					addUnitTo(patch.deferred, modName, unitName);

		patch.changes = semantic.patchClassesInPlace(patches,
			{reads: patch.reads, kept: (_, _) -> false, verify: false});
		if (patch.changes == null) return false;
		var oldFile = snapshot.declarationKeys.kept(dirtyId)?.file;
		var keys = FrontendTypingPhase.moduleDeclarationKeys(snapshot, dirtyId, built);
		semantic.fastDeclarationKeys?.updateModule(oldFile, keys);
		for (name in checkedModules) {
			var affected = checkedAffectedByModule.get(name);
			var state = snapshot.modules.get(name);
			if (state == null || (name != dirtyState.name && hasReleasedUnits(state, readsBodies))) return false;
			var wanted:Map<String, Bool> = [];
			if (affected != null) for (u in affected.keys()) {
				var origin = state.units.typed(u)?.origin ?? LambdaName.outermost(u);
				if (name != dirtyState.name
					|| (UnitKind.of(origin) != Initializer && UnitKind.of(origin) != Declaration))
					wanted.set(origin, true);
			}
			if (name != dirtyState.name) {
				var again = bodiesTypedAgain(semantic, state);
				if (again == null) return false;
				for (u in again.keys()) wanted.set(state.units.typed(u)?.origin ?? LambdaName.outermost(u), true);
				if (Maps.isEmpty(wanted)) continue;
				var ast = state.ast ?? state.lastGoodAst;
				if (ast == null) return false;
				var resolved = diffBodyOnly(name, ast, ast, snapshot.purity, wanted);
				if (resolved == null) return false;
				var checked = new CheckedModule(state, state.copy(), ast);
				canonicalize(context, programNames, checked, resolved);
				edit.modules.push(checked);
				continue;
			}
			for (qn in diff.changedMethods.keys()) wanted.set(qn, true);
			for (cls in built.classes) for (method in cls.methods) {
				var qn = cls.name + "." + method.name;
				if (!wanted.exists(qn)) continue;
				if (method.isInline == true || method.isExtern == true
					|| AstFunctions.leavesSignatureToInference(method)) return false;
				if (cls.typeParameters.length > 0
					|| (method.typeParameters != null && method.typeParameters.length > 0))
					patch.genericChecks.push({key: qn, fn: method, owner: cls.name, isStatic: method.isStatic});
				else edit.dirty.targets.push(bodyTarget(qn, cls.name, cls, method));
			}
		}
		for (removed in diff.removedMethods) {
			removeOwnedLambdas(writable, removed);
			writable.units.removeFunction(removed);
		}
		for (name in diff.removedMethods.concat(diff.removedFieldInits)) {
			writable.typingWarnings.remove(name);
			var id = facts.existing(FactAspect.Unit, name);
			if (id >= 0) facts.removeUnit(id);
		}
		for (target in diff.shiftedMethods) relocate(edit.dirty, target, true);
		return true;
	}

	static function commitMembers(snapshot:SessionState, edit:SingleFileEdit, patch:MemberPatch):Void {
		var facts = snapshot.declarationFacts, reads = patch.reads;
		// Publish DeclarationReads for re-typed units (skipping Declaration units so full builds refresh TypedClass).
		for (unit => read in reads.units) {
			if (UnitKind.of(unit) == Declaration)
				continue;
			var modName = edit.owners.get(unit);
			if (modName == null && UnitKind.of(unit) == Initializer)
				modName = edit.dirty.writable.name;
			if (modName == null)
				continue;
			var specializations:Null<Array<Int>> = null;
			if (!reads.checkOnly.exists(unit))
				for (fact in read)
					if (facts.aspect(fact) == FactAspect.Unit
						&& GeneratedNames.isSpecialization(facts.name(fact))) {
						if (specializations == null)
							specializations = [];
						specializations.push(fact);
					}
			var id = facts.id(FactAspect.Unit, unit);
			facts.recordUnit(id, new UnitReads(facts.revision, facts.withoutCoveredFields(read), modName,
				specializations, reads.standalone.exists(unit), null));
		}

		patch.changes?.commit();
		patch.started = false;
		snapshot.semanticProgramAt = facts.revision;
		snapshot.sessionScope.assemblySnapshot = null;
		snapshot.sessionScope.registrationSummary = null;
		snapshot.sessionScope.unitCheck = null;
		snapshot.committed = snapshot.queries.commit();
		snapshot.queries.keepRollbackTo(snapshot.committed);
		snapshot.consumeFastBodyRetyped();
		for (defMod => defUnits in patch.deferred) {
			var defState = snapshot.modules.get(defMod);
			if (defState == null)
				continue;
			var defWritable = defState.copy();
			var merged = defState.deferredBodies?.copy() ?? new Map<String, Bool>();
			for (u in defUnits.keys())
				merged.set(u, true);
			defWritable.deferredBodies = merged;
			snapshot.modules.set(defMod, defWritable);
		}
	}

	static function sameModuleScope(oldAst:AstProgram, newAst:AstProgram):Bool {
		if (oldAst.packageName != newAst.packageName)
			return false;
		if (oldAst.imports.length != newAst.imports.length)
			return false;
		for (i in 0...oldAst.imports.length) {
			var a = oldAst.imports[i], b = newAst.imports[i];
			if (a.path != b.path || a.alias != b.alias)
				return false;
		}
		var oldUsings = oldAst.usings ?? [], newUsings = newAst.usings ?? [];
		if (oldUsings.length != newUsings.length)
			return false;
		for (i in 0...oldUsings.length)
			if (oldUsings[i].path != newUsings[i].path)
				return false;
		if (oldAst.aliases.length != newAst.aliases.length)
			return false;
		for (i in 0...oldAst.aliases.length)
			if (!sameDigest(d -> d.alias(oldAst.aliases[i], PositionsCount.Ignored),
				d -> d.alias(newAst.aliases[i], PositionsCount.Ignored)))
				return false;
		if (oldAst.interfaces.length != newAst.interfaces.length)
			return false;
		for (i in 0...oldAst.interfaces.length)
			if (!sameDigest(d -> d.interfaceDeclaration(oldAst.interfaces[i], PositionsCount.Ignored),
				d -> d.interfaceDeclaration(newAst.interfaces[i], PositionsCount.Ignored)))
				return false;
		if (oldAst.enums.length != newAst.enums.length)
			return false;
		for (i in 0...oldAst.enums.length)
			if (!sameDigest(d -> d.enumDeclaration(oldAst.enums[i], PositionsCount.Ignored),
				d -> d.enumDeclaration(newAst.enums[i], PositionsCount.Ignored)))
				return false;
		if (oldAst.abstracts.length != newAst.abstracts.length)
			return false;
		for (i in 0...oldAst.abstracts.length)
			if (!sameDigest(d -> d.abstractDeclaration(oldAst.abstracts[i], PositionsCount.Ignored),
				d -> d.abstractDeclaration(newAst.abstracts[i], PositionsCount.Ignored)))
				return false;
		var oldDims = oldAst.dimensions ?? [], newDims = newAst.dimensions ?? [];
		if (oldDims.length != newDims.length)
			return false;
		for (i in 0...oldDims.length)
			if (!sameDigest(d -> d.dimensionDeclaration(oldDims[i], PositionsCount.Ignored),
				d -> d.dimensionDeclaration(newDims[i], PositionsCount.Ignored)))
				return false;
		var oldFields = oldAst.fields ?? [], newFields = newAst.fields ?? [];
		if (oldFields.length != newFields.length)
			return false;
		if (oldFields.length > 0
			&& !sameDigest(d -> d.fields(oldFields, PositionsCount.Ignored),
			d -> d.fields(newFields, PositionsCount.Ignored)))
			return false;

		return true;
	}

	/**
	 * Verifies `newAst` differs from `oldAst` ONLY in class fields/methods (no imports, non-class types, class
	 * headers, constructors, inline/extern/inferred/pure/noReturn/generic-class-method changes).
	 */
	static function diffClassMembersOnly(moduleName:String, oldAst:AstProgram, newAst:AstProgram,
			purity:ProgramPurity, again:Map<String, Bool>):Null<ClassMemberDiff> {
		if (oldAst.functions.length != newAst.functions.length)
			return null;
		for (i in 0...oldAst.functions.length) {
			if (!sameDigest(d -> d.functionDeclaration(oldAst.functions[i], PositionsCount.Ignored),
				d -> d.functionDeclaration(newAst.functions[i], PositionsCount.Ignored)))
				return null;
		}
		if (oldAst.classes.length == 0 || oldAst.classes.length != newAst.classes.length)
			return null;

		var changedFields:Map<String, Bool> = [];
		var removedFieldInits:Array<String> = [];
		var changedMethods:Map<String, Bool> = [];
		var shiftedMethods:Array<FastBodyTarget> = [];
		var removedMethods:Array<String> = [];
		var anyMemberChange = false;
		var onlyAddedFields = true;

		function hasDeclaredCtor(cls:AstClass):Bool {
			for (m in cls.methods)
				if (m.name == "new")
					return true;
			return false;
		}

		for (ci in 0...oldAst.classes.length) {
			var oldCls = oldAst.classes[ci], newCls = newAst.classes[ci];
			if (oldCls.name != newCls.name || oldCls.visibility != newCls.visibility)
				return null;
			if (oldCls.isStruct == true || newCls.isStruct == true || oldCls.isExtern == true
				|| newCls.isExtern == true)
				return null;
			if (hasDeclaredCtor(oldCls) != hasDeclaredCtor(newCls))
				return null;
			if (!CanonicalDigest.sameClassHeaders(oldCls, newCls))
				return null;
			var className = ModuleCanonicalizer.typePath(moduleName, newAst.packageName, newCls.name,
				newCls.visibility);
			var isGeneric = newCls.typeParameters.length > 0;

			// Compare fields by name.
			var oldFieldByName:Map<String, AstField> = [for (f in oldCls.fields) f.name => f];
			var newFieldByName:Map<String, AstField> = [];
			for (nf in newCls.fields) {
				if (nf.type == null || nf.isInline == true)
					return null;
				if (newFieldByName.exists(nf.name))
					return null;
				newFieldByName.set(nf.name, nf);
				var of = oldFieldByName.get(nf.name);
				if (of != null) {
					final previous = of;
					if (sameDigest(d -> d.fields([previous], PositionsCount.Ignored),
						d -> d.fields([nf], PositionsCount.Ignored))) continue;
					onlyAddedFields = false;
				}
				anyMemberChange = true;
				if (nf.initializer != null)
					changedFields.set(className + "." + nf.name, true);
			}
			for (of in oldCls.fields) {
				if (of.isInline == true)
					return null;
				if (!newFieldByName.exists(of.name)) {
					anyMemberChange = true;
					onlyAddedFields = false;
					if (of.initializer != null)
						removedFieldInits.push(UnitKind.initializer(className, of.name));
				}
			}

			// Compare methods by name.
			var oldMethodByName:Map<String, AstFunction> = [for (m in oldCls.methods) m.name => m];
			var newMethodByName:Map<String, AstFunction> = [];
			for (nm in newCls.methods) {
				if (newMethodByName.exists(nm.name))
					return null;
				newMethodByName.set(nm.name, nm);
				var qn = className + "." + nm.name;
				var om = oldMethodByName.get(nm.name);
				var changed = om == null || !sameSignature(om, nm) || !sameBody(om, nm);

				if (om != null && !changed && !again.exists(qn)) {
					if (om.span.start != nm.span.start)
						shiftedMethods.push(bodyTarget(qn, className, newCls, nm, om));
					continue;
				}
				if (isGeneric || nm.name == "new" || nm.isInline == true || nm.isExtern == true
					|| (nm.typeParameters != null && nm.typeParameters.length > 0)
					|| AstFunctions.leavesSignatureToInference(nm))
					return null;
				if (om != null && (om.isInline == true || om.isExtern == true
					|| (om.typeParameters != null && om.typeParameters.length > 0)
					|| purity.pure.exists(qn) || purity.noReturn.exists(qn))) return null;
				if (changed) {
					anyMemberChange = true;
					onlyAddedFields = false;
				}
				changedMethods.set(qn, true);
			}
			for (om in oldCls.methods) {
				if (!newMethodByName.exists(om.name)) {
					var qn = className + "." + om.name;
					if (isGeneric || om.name == "new" || om.isInline == true || om.isExtern == true
						|| (om.typeParameters != null && om.typeParameters.length > 0)
						|| purity.pure.exists(qn) || purity.noReturn.exists(qn))
						return null;
					anyMemberChange = true;
					onlyAddedFields = false;
					removedMethods.push(qn);
				}
			}
		}

		for (u in again.keys())
			if (!changedMethods.exists(u) && !removedMethods.contains(u))
				return null;
		if (!anyMemberChange)
			return null;
		return {
			changedFields: changedFields,
			removedFieldInits: removedFieldInits,
			changedMethods: changedMethods,
			shiftedMethods: shiftedMethods,
			removedMethods: removedMethods,
			onlyAddedFields: onlyAddedFields
		};
	}

	static function sameSignature(a:AstFunction, b:AstFunction):Bool
		return sameDigest(d -> d.functionDeclaration(a, PositionsCount.Ignored, FUNCTION_BODY_SKIP),
			d -> d.functionDeclaration(b, PositionsCount.Ignored, FUNCTION_BODY_SKIP));

	static function sameBody(a:AstFunction, b:AstFunction):Bool
		return sameDigest(d -> d.body(a.body, PositionsCount.Ignored), d -> d.body(b.body, PositionsCount.Ignored));

	static function bodyTarget(name:String, owner:Null<String>, cls:Null<AstClass>, fn:AstFunction,
			?shiftedFrom:AstFunction):FastBodyTarget {
		var delta = shiftedFrom != null && sameSourceSlice(shiftedFrom.span, fn.span)
			? fn.span.start - shiftedFrom.span.start : 0;
		return {
			canonicalName: name, owner: owner, isStatic: owner == null || fn.isStatic, classDecl: cls, fn: fn,
			bodyChanged: shiftedFrom == null, shiftDelta: delta,
			oldFile: shiftedFrom == null || delta == 0 ? null : shiftedFrom.span.file
		};
	}

	/**
	 * The lint facts the modules `names` of `state` keep for their units (`ModuleUnit.lintFacts`), by module and then by unit name,
	 * so the same program lists them in the same order.
	 */
	static function programLintFacts(state:SessionState, names:Array<String>):{
		unboundLocals:Array<compiler.types.TypedAst.UnboundLocal>,
		nonExceptionThrows:Array<compiler.types.TypedAst.NonExceptionThrow>,
		lambdaTrailingValues:Array<compiler.types.TypedAst.LambdaTrailingValue>,
		typedefMutations:Array<compiler.types.TypedAst.TypedefMutation>,
		discardedResults:Array<compiler.types.TypedAst.DiscardedResult>,
		unclosedDisposables:Array<compiler.types.TypedAst.UnclosedDisposable>,
		mutexDeferReleases:Array<compiler.types.TypedAst.MutexDeferRelease>
	} {
		var unboundLocals:Array<compiler.types.TypedAst.UnboundLocal> = [],
			nonExceptionThrows:Array<compiler.types.TypedAst.NonExceptionThrow> = [],
			lambdaTrailingValues:Array<compiler.types.TypedAst.LambdaTrailingValue> = [],
			typedefMutations:Array<compiler.types.TypedAst.TypedefMutation> = [],
			discardedResults:Array<compiler.types.TypedAst.DiscardedResult> = [],
			unclosedDisposables:Array<compiler.types.TypedAst.UnclosedDisposable> = [],
			mutexDeferReleases:Array<compiler.types.TypedAst.MutexDeferRelease> = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null || !module.units.anyLintFacts())
				continue;
			var held:Map<String, Array<compiler.types.TypedAst.LintFact>> = [];
			module.units.forEachLintFacts((unit, record) -> {
				var facts = record.lintFacts;
				if (facts != null)
					held.set(unit, facts);
			});
			var units = [for (unit in held.keys()) unit];
			std.Comparison.sort(units);
			for (unit in units) {
				var facts = held.get(unit);
				if (facts == null)
					continue;
				for (fact in facts)
					switch fact {
						case Unbound(local): unboundLocals.push(local);
						case NonExceptionThrown(thrown): nonExceptionThrows.push(thrown);
						case TrailingValue(lambda): lambdaTrailingValues.push(lambda);
						case TypedefMutated(mutation): typedefMutations.push(mutation);
						case ResultDiscarded(result): discardedResults.push(result);
						case DisposableUnclosed(disposable): unclosedDisposables.push(disposable);
						case MutexWithoutDefer(release): mutexDeferReleases.push(release);
					}
			}
		}
		return {
			unboundLocals: unboundLocals,
			nonExceptionThrows: nonExceptionThrows,
			lambdaTrailingValues: lambdaTrailingValues,
			typedefMutations: typedefMutations,
			discardedResults: discardedResults,
			unclosedDisposables: unclosedDisposables,
			mutexDeferReleases: mutexDeferReleases
		};
	}

	static function cleanupTypingBindings(semantic:SemanticProgram,
			typingSession:Null<TypingSession>, prevTypes:compiler.types.DeclarationTypes):Void {
		semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
		semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
		semantic.declarations.bindReads(null);
		semantic.declarations.bindTypes(prevTypes);
		typingSession?.types?.endTyping();
	}

	/**
	 * The bodies of `state` that failed in the analysis before, or named what there is not (`SemanticProgram.toleratedIn`): an edit of
	 * the module types them again wherever it is. Null when a declaration of the module names what there is not, which only the full
	 * analysis finds again.
	 */
	static function bodiesTypedAgain(semantic:SemanticProgram,
			state:ModuleState):Null<Map<String, Bool>> {
		var again:Map<String, Bool> = [],
			failed = state.failedBodies,
			tolerated = semantic.tolerated,
			functions = semantic.toleratedIn;
		if (failed != null)
			for (name in failed.keys())
				again.set(name, true);
		if (tolerated != null && functions != null)
			for (index in 0...tolerated.length)
				if (tolerated[index].span.file.path == state.source.path) {
					var fn = functions[index];
					if (fn == null)
						return null;
					again.set(fn, true);
				}
		return again;
	}

	/** Records in `semantic` what the bodies `typed` again tolerated, in place of what they did before. */
	static function replaceTolerated(semantic:SemanticProgram, typed:Map<String, Bool>,
			found:Array<Diagnostic>, foundIn:Array<Null<String>>):Void {
		var tolerated = semantic.tolerated, functions = semantic.toleratedIn;
		if (tolerated == null || functions == null)
			return;
		var index = tolerated.length;
		while (index-- > 0) {
			var fn = functions[index];
			if (fn != null && typed.exists(fn)) {
				tolerated.splice(index, 1);
				functions.splice(index, 1);
			}
		}
		for (index in 0...found.length) {
			tolerated.push(found[index]);
			functions.push(foundIn[index]);
		}
	}

	static function removeOwnedLambdas(state:ModuleState, ownerName:String):Void {
		var toRemove:Array<String> = [];
		for (name => unit in state.units.all) {
			var fn = unit.typed;
			if (fn != null && fn.origin == ownerName && name != ownerName)
				toRemove.push(name);
		}
		for (name in toRemove)
			state.units.removeFunction(name);
	}

	static function hasReleasedUnits(state:ModuleState, requireTyped:Bool = false):Bool {
		for (name => unit in state.units.all)
			if (unit.typed != null ? unit.typed.releasedReaches != null : (requireTyped
				&& !LambdaName.is(name) && UnitKind.initializedClass(name) == null))
				return true;
		return false;
	}

	static function sameLeftOut(left:Array<compiler.semantic.TargetOnly.LeftOutDeclaration>,
			right:Array<compiler.semantic.TargetOnly.LeftOutDeclaration>):Bool {
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i].type != right[i].type || left[i].member != right[i].member)
				return false;
		return true;
	}

	static function sameDigest(left:(CanonicalDigest) -> Void, right:(CanonicalDigest) -> Void):Bool {
		var a = new WideDigest(), b = new WideDigest();
		left(new CanonicalDigest(a));
		a.finish();
		right(new CanonicalDigest(b));
		b.finish();
		return a.first == b.first && a.second == b.second && a.third == b.third && a.fourth == b.fourth;
	}

	/**
	 * Verifies `newAst` differs from `oldAst` ONLY in non-inline, explicitly-typed function/method bodies,
	 * returning the list of functions to retype (changed bodies + any shifted bodies within `MAX_FAST_SHIFTED_FUNCTIONS`),
	 * or null if any declaration, import, field, constructor, signature, or unsupported construct changed. The functions `again`
	 * names are retyped whether or not their bodies changed; null when one cannot be.
	 */
	static function diffBodyOnly(moduleName:String, oldAst:AstProgram, newAst:AstProgram,
			purity:ProgramPurity,
			again:Map<String, Bool>):Null<Array<FastBodyTarget>> {

		var targets:Array<FastBodyTarget> = [];
		var shiftedCount = 0, retyped = 0;
		// An affected caller in an untouched module already has the same AST. Only resolve its selected names.
		var selectingCallers = oldAst == newAst;
		function collect(before:Array<AstFunction>, after:Array<AstFunction>, owner:Null<String>,
				cls:Null<AstClass>):Bool {
			if (before.length != after.length) return false;
			for (i in 0...after.length) {
				var old = before[i], fn = after[i];
				var name = owner == null
					? ModuleCanonicalizer.canonicalName(moduleName, fn.name) : owner + "." + fn.name;
				var retry = again.exists(name);
				if (selectingCallers && !retry) continue;
				if (!selectingCallers && !sameSignature(old, fn)) return false;
				var changed = !selectingCallers && !sameBody(old, fn);
				var shift = !changed && !retry;
				if (shift && (shiftedCount >= MAX_FAST_SHIFTED_FUNCTIONS
					|| (old.span.start == fn.span.start && old.span.end == fn.span.end))) continue;
				if (fn.name == "new" || fn.isInline == true || fn.isExtern == true
					|| (cls != null && (cls.typeParameters.length > 0 || cls.isExtern == true))
					|| (fn.typeParameters != null && fn.typeParameters.length > 0)
					|| AstFunctions.leavesSignatureToInference(fn)
					|| ((changed || selectingCallers) && purity.noReturn.exists(name))) {
					if (shift) continue;
					return false;
				}
				if (retry) retyped++;
				if (shift) shiftedCount++;
				targets.push(bodyTarget(name, owner, cls, fn, shift ? old : null));
			}
			return true;
		}
		if (!collect(oldAst.functions, newAst.functions, null, null) || oldAst.classes.length != newAst.classes.length)
			return null;
		for (i in 0...oldAst.classes.length) {
			var old = oldAst.classes[i], cls = newAst.classes[i];
			if (!selectingCallers
				&& !sameDigest(d -> d.classDeclaration(old, PositionsCount.Ignored, CLASS_HEADER_SKIP),
				d -> d.classDeclaration(cls, PositionsCount.Ignored, CLASS_HEADER_SKIP))) return null;
			var owner = ModuleCanonicalizer.typePath(moduleName, newAst.packageName, cls.name, cls.visibility);
			if (!collect(old.methods, cls.methods, owner, cls)) return null;
		}
		// One of an abstract, or named otherwise, is not among them.
		return retyped < Maps.size(again) ? null : targets;
	}

	static function sameSourceSlice(left:compiler.core.Source.SourceSpan,
			right:compiler.core.Source.SourceSpan):Bool {
		var len = left.end - left.start;
		if (len <= 0 || len != right.end - right.start)
			return false;
		var lb = left.file.bytes, rb = right.file.bytes;
		if (left.start < 0 || left.end > lb.length || right.start < 0 || right.end > rb.length)
			return false;
		for (i in 0...len)
			if (lb.get(left.start + i) != rb.get(right.start + i))
				return false;
		return true;
	}

	static function shiftDiagnostic(diagnostic:Diagnostic, oldFile:compiler.core.Source.SourceFile,
			newFile:compiler.core.Source.SourceFile, delta:Int):Diagnostic {
		if (diagnostic.span.file.path != oldFile.path)
			return diagnostic;
		var moved = new Diagnostic(diagnostic.code, diagnostic.message,
			newFile.span(diagnostic.span.start + delta, diagnostic.span.end + delta),
			diagnostic.severity, diagnostic.fixes, diagnostic.unresolvedName);
		for (note in diagnostic.notes)
			moved.notes.push(note);
		return moved;
	}

	static function shiftTypedFunction(fn:TypedFunction, oldFile:compiler.core.Source.SourceFile,
			newFile:compiler.core.Source.SourceFile, delta:Int):TypedFunction {
		var nextSpan = fn.span.file.path == oldFile.path
			? newFile.span(fn.span.start + delta, fn.span.end + delta) : fn.span;
		var nextBody = fn.body == null ? null : fn.body.shiftSpans(oldFile, newFile, delta);
		var nextWarnings = fn.warnings == null ? null : [
			for (w in fn.warnings)
				shiftDiagnostic(w, oldFile, newFile, delta)
		];
		return {
			name: fn.name,
			role: fn.role,
			origin: fn.origin,
			originKind: fn.originKind,
			typeArguments: fn.typeArguments,
			owner: fn.owner,
			physicalOwner: fn.physicalOwner,
			isStatic: fn.isStatic,
			isConstructor: fn.isConstructor,
			isInline: fn.isInline,
			isKept: fn.isKept,
			isExposed: fn.isExposed,
			isNullSafe: fn.isNullSafe,
			isNoGc: fn.isNoGc,
			arguments: fn.arguments,
			result: fn.result,
			dispatchEntry: fn.dispatchEntry,
			body: nextBody,
			cells: fn.cells,
			cellCaptures: fn.cellCaptures,
			span: nextSpan,
			warnings: nextWarnings,
			releasedReaches: fn.releasedReaches
		};
	}

	/** O(1) source-text retirement for single-file fast-path edits, avoiding a 1,000-module `heldSourcesNow()` sweep. */
	static function retireFastSupersededSource(snapshot:SessionState, moduleName:String,
			oldSource:Null<compiler.core.Source.SourceFile>,
			currentSource:compiler.core.Source.SourceFile):Void {
		if (oldSource == null || oldSource.origin == currentSource.origin)
			return;
		var oldOrigin = oldSource.origin;
		var canonical = snapshot.canonicalOf(moduleName);
		if (canonical != null) {
			if (canonical.classes.length > 0 && canonical.classes[0].span.file.origin == oldOrigin)
				return;
			if (canonical.functions.length > 0 && canonical.functions[0].span.file.origin == oldOrigin)
				return;
			if (canonical.enums.length > 0 && canonical.enums[0].span.file.origin == oldOrigin)
				return;
			if (canonical.interfaces.length > 0 && canonical.interfaces[0].span.file.origin == oldOrigin)
				return;
			if (canonical.abstracts.length > 0 && canonical.abstracts[0].span.file.origin == oldOrigin)
				return;
			if (canonical.aliases.length > 0 && canonical.aliases[0].span.file.origin == oldOrigin)
				return;
		}
		var current = snapshot.modules.get(moduleName);
		if (current != null)
			for (d in current.diagnostics)
				if (d.span.file.origin == oldOrigin)
					return;
		oldOrigin.releaseText(true);
	}

	static function diagnosticFingerprint(diagnostics:Array<Diagnostic>):String
		return [
			for (diagnostic in diagnostics)
				diagnostic.code
				+ ":"
				+ diagnostic.span.file.path
				+ ":"
				+ diagnostic.span.start
				+ ":"
				+ diagnostic.span.end
				+ ":"
				+ diagnostic.message
		].join("\n");
}
