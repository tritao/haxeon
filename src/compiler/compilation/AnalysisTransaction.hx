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
import compiler.semantic.SemanticAssembly;
import compiler.semantic.SemanticModel;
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

private typedef FastBodyTarget = {
	final canonicalName:String;
	final owner:Null<String>;
	final isStatic:Bool;
	final classDecl:Null<AstClass>;
	final fn:AstFunction;
	final bodyChanged:Bool;
	final shiftDelta:Int;
	final oldFile:Null<compiler.core.Source.SourceFile>;
}

private typedef FastFieldTarget = {
	final className:String;
	final fieldName:String;
}

private typedef ClassMemberDiff = {
	final changedFields:Array<FastFieldTarget>;
	final removedFieldInits:Array<String>;
	final changedMethods:Array<FastBodyTarget>;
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

	/** Leave the other modules' bodies for later (`AnalysisRequest.defersBodies`). */
	final defersBodies:Bool;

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
		this.defersBodies = request.defersBodies ?? false;
		this.compiler = compiler;
		this.entryModule = entryModule;
		this.token = token;
	}

	public function run():AnalysisResult {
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
			context.defersBodies = defersBodies;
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
		if ((semantic.tolerated != null) != tolerateUnresolved)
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

		var inProgram:Map<String, Bool> = [];
		var dirtyStates:Array<ModuleState> = [];
		for (name in programNames.moduleOrder) {
			inProgram.set(name, true);
			var state = snapshot.modules.get(name);
			if (state == null || ModuleReachability.isPlaceholder(state))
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
			if (!inProgram.exists(entryModule))
				return null;
			if (requireEntry) {
				var entryState = snapshot.modules.get(entryModule),
					entryAst = entryState == null ? null : (entryState.ast ?? entryState.lastGoodAst);
				if (entryAst == null || ModuleOutline.entryPointOf(entryModule, entryAst) == null)
					return null;
			}
		}
		for (root in roots)
			if (!inProgram.exists(root))
				return null;
		for (root in compiler.rootModules)
			if (!inProgram.exists(root))
				return null;

		var result:Null<AnalysisResult> = null;
		if (dirtyStates.length == 0)
			result = tryNoOpFastPath(snapshot, programNames, startedAt);
		// Each module is kept as it is typed: one that leaves the fast path leaves those before it typed for the full analysis.
		var allowMemberPatch = dirtyStates.length == 1;
		for (dirtyState in dirtyStates) {
			result = trySingleFileBodyFastPath(snapshot, programNames, semantic, typedDeclarations, dirtyState,
				startedAt, allowMemberPatch);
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

	/** Whether the analysis reads the bodies of a module that has some no analysis typed (`ModuleState.deferredBodies`). */
	function asksDeferred(snapshot:SessionState):Bool {
		function deferred(name:String):Bool {
			var state = snapshot.modules.get(name);
			return state != null && state.deferredBodies != null;
		}
		for (name in [entryModule].concat(roots))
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

	function trySingleFileBodyFastPath(snapshot:SessionState, programNames:ProgramNames,
			semantic:compiler.semantic.SemanticProgram, typedDeclarations:TypedDeclarations,
			dirtyState:ModuleState, startedAt:Float, allowMemberPatch:Bool = false):Null<AnalysisResult> {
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
		if (!dependenciesSubset(writable.dependencies,
			keepsFailures() ? dirtyState.dependencies.concat(programNames.moduleOrder) : dirtyState.dependencies))
			return null;

		if (PeakProbe.on())
			PeakProbe.mark("fast-parse-done", dirtyState.name);
		var keepsFailures = this.keepsFailures(),
			again:Map<String, Bool> = [];
		if (keepsFailures) {
			var found = bodiesTypedAgain(semantic, dirtyState);
			if (found == null)
				return null;
			again = found;
		}
		var targets = diffBodyOnly(dirtyState.name, oldAst, newAst, snapshot.purity, again);
		if (targets == null) {
			if (allowMemberPatch && keepsFailures && indexSemantics && !lowers && !describesDeclarations
				&& !compiler.publicationPersistence().tracking && writable.syntaxRepairs.length == 0)
				return trySingleFileClassMemberFastPath(snapshot, programNames, semantic, typedDeclarations,
					dirtyState, writable, context, startedAt);
			return null;
		}
		// If the file had prior diagnostics and only whitespace/comments changed, let the normal path re-verify. So with syntax the
		// parser repaired, which no body typed here fails.
		if (!keepsFailures && targets.length == 0
			&& (dirtyState.diagnostics.length > 0 || writable.syntaxRepairs.length > 0))
			return null;
		if (PeakProbe.on())
			PeakProbe.mark("fast-diff-done", "targets=" + targets.length);

		// Preserve inferred field types & signatures for unchanged declarations in this module.
		if (indexSemantics && oldModel != null && newModel != null) {
			for (key => type in oldModel.index.inferredFieldTypes)
				newModel.index.inferredFieldTypes.set(key, type);
			for (key => sig in oldModel.index.inferredSignatures)
				newModel.index.inferredSignatures.set(key, sig);
		}

		// Relocate purely byte-shifted unchanged functions in O(body) without re-typing, and canonicalize only the rest.
		var retypedNames:Array<String> = [];
		var typedFunctions:Array<TypedFunction> = [];
		var retypedFunctions:Array<TypedFunction> = [];
		var typedCount = 0;
		var previousDiagnostics = dirtyState.diagnostics;
		var partial:Array<TypedFunction> = [];
		var retypeTargets:Array<FastBodyTarget> = [];
		for (target in targets) {
			var oldFile = target.oldFile;
			if (!target.bodyChanged && target.shiftDelta != 0 && oldFile != null) {
				var existingUnit = writable.units.all.get(target.canonicalName);
				var existingFn = existingUnit == null ? null : existingUnit.typed;
				var canShift = existingUnit != null && existingFn != null && existingFn.body != null
					&& existingFn.releasedReaches == null && existingUnit.lintFacts == null
					&& existingFn.span.file.path == oldFile.path
					&& existingFn.span.start + target.shiftDelta == target.fn.span.start;
				var ownedLambdas:Array<{
					name:String,
					fn:TypedFunction,
					opened:Null<Map<String, Bool>>,
					enums:Null<Map<String, Bool>>
				}> = [];
				if (canShift) {
					for (unitName => unit in writable.units.all) {
						var lfn = unit.typed;
						if (lfn != null && lfn.origin == target.canonicalName && unitName != target.canonicalName) {
							if (lfn.body == null || lfn.releasedReaches != null || unit.lintFacts != null) {
								canShift = false;
								break;
							}
							ownedLambdas.push({
								name: unitName,
								fn: lfn,
								opened: unit.openedStructures,
								enums: unit.enumSpecializations
							});
						}
					}
				}
				if (canShift && existingUnit != null && existingFn != null) {
					var shiftedFn = shiftTypedFunction(existingFn, oldFile, writable.source, target.shiftDelta);
					writable.units.setTyped(shiftedFn.name, shiftedFn, writable.revision,
						existingUnit.openedStructures, existingUnit.enumSpecializations);
					typedFunctions.push(shiftedFn);
					for (entry in ownedLambdas) {
						var shiftedLambda = shiftTypedFunction(entry.fn, oldFile, writable.source, target.shiftDelta);
						writable.units.setTyped(entry.name, shiftedLambda, writable.revision, entry.opened,
							entry.enums);
						typedFunctions.push(shiftedLambda);
					}
					var prevWarnings = writable.typingWarnings.get(target.canonicalName);
					if (prevWarnings != null && prevWarnings.length > 0)
						writable.typingWarnings.set(target.canonicalName, [
							for (w in prevWarnings)
								shiftDiagnostic(w, oldFile, writable.source, target.shiftDelta)
						]);
					continue;
				}
			}
			retypeTargets.push(target);
		}

		if (retypeTargets.length > 0) {
			var index = programNames.index(),
				packageName = newAst.packageName,
				scope = new ModuleScope(dirtyState.name, newAst,
					SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(newAst.imports),
					programNames.otherNameTargets),
					packageName == null ? null : index.visibleTypes(packageName), writable.leftOut, programNames,
					index);
			var bodyBuilder = new AstBodyBuilder();
			var canonicalTargets:Array<{target:FastBodyTarget, canonical:AstFunction}> = [];
			for (target in retypeTargets) {
				var classDecl = target.classDecl;
				var canonical = ModuleCanonicalizer.canonicalFunction(target.fn, dirtyState.name, scope.locals,
					target.owner == null ? null : target.canonicalName,
					classDecl == null ? scope.aliases : scope.ofClass(classDecl), bodyBuilder);
				if (target.owner != null)
					canonical = AstFunctions.withName(canonical, target.fn.name);
				canonicalTargets.push({target: target, canonical: canonical});
			}

			var typingSession = new TypingSession(context.natives.signatures(), snapshot.genericSpecializations.copy(),
				context.nativeLayoutTarget());
			typingSession.recordsLambdaTrailingValues = context.options.lambdaTrailingValues;
			typingSession.nullSafety.rules = context.options.nullSafety;
			typingSession.keepsCheckedBodies = true;
			typingSession.keepsPartialBodies = true;
			typingSession.recordsUnitLintFacts = context.session != null;
			var factsForSpec = snapshot.declarationFacts;
			typingSession.skipValidatedSpecialization = (origin, specName) -> {
				var id = factsForSpec.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, specName);
				return id >= 0 && factsForSpec.unitRecord(id) != null;
			};
			var bodyTyper = BodyTyper.fromSession(typingSession);

			var cachedKeys = semantic.fastDeclarationKeys;
			if (cachedKeys == null) {
				var moduleKeys:Array<compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys> = [];
				for (name in programNames.moduleOrder) {
					var keys = snapshot.declarationKeys.kept(snapshot.inputs.moduleId(name));
					if (keys != null)
						moduleKeys.push(keys);
				}
				cachedKeys = new compiler.types.typing.DeclarationKeys(semantic, moduleKeys);
				semantic.fastDeclarationKeys = cachedKeys;
			} else
				cachedKeys.clearTransient();
			for (entry in canonicalTargets)
				cachedKeys.registerKnown(entry.canonical, entry.target.canonicalName, false);
			var prevSourcePackages = new compiler.SourcePackages(context.options.sourcePackages);
			var localTolerated:Null<Array<Diagnostic>> = tolerateUnresolved ? [] : null;
			var localToleratedIn:Null<Array<Null<String>>> = tolerateUnresolved ? [] : null;
			var prevDeclTypes = semantic.declarations.types;
			semantic.declarations.bindSourcePackages(prevSourcePackages);
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(localTolerated, localToleratedIn);
			typingSession.bindSemantic(semantic, bodyTyper.defaultValueType, null, null, false, cachedKeys);
			typingSession.bindNominalDeclarations();
			typingSession.noReturnFunctions = snapshot.purity.noReturn;
			typingSession.usePureFunctions(snapshot.purity.pure, () -> snapshot.purity.currentTables(), false);
			// Seed only unannotated signatures and unannotated fields from the warm session (cached per SemanticProgram).
			var declTypes = typingSession.types;
			if (declTypes != null && !Maps.isEmpty(programNames.inferredDeclarations)) {
				var cachedInferred = semantic.fastInferredSignatures;
				var inferredByKey:Map<String, compiler.types.DeclarationTypes.InferredSignature>;
				if (cachedInferred == null) {
					inferredByKey = [];
					for (modState in snapshot.modules) {
						var record = modState.sessionRecord;
						if (record != null)
							for (key => sig in record.inferredSignatures)
								inferredByKey.set(key, sig);
					}
					semantic.fastInferredSignatures = inferredByKey;
				} else
					inferredByKey = cachedInferred;
				if (!Maps.isEmpty(inferredByKey))
					declTypes.seedFunctions(key -> inferredByKey.get(key), [], false);
				var cachedFields = semantic.fastInferredFields;
				var inferredFields:Map<String, compiler.types.Type.CompilerType>;
				if (cachedFields == null) {
					inferredFields = [];
					for (cls in typedDeclarations.classes)
						for (field in cls.fields) {
							var key = cls.name + "." + field.name;
							if (programNames.inferredDeclarations.exists(key))
								inferredFields.set(key, field.type);
						}
					semantic.fastInferredFields = inferredFields;
				} else
					inferredFields = cachedFields;
				for (key => fieldType in inferredFields)
					declTypes.seedField(key, fieldType);
			}
			if (PeakProbe.on())
				PeakProbe.mark("fast-bind-done", "targets=" + canonicalTargets.length);

			var recoveredErrors:Array<Diagnostic> = [];
			var lintRecords = new UnitRecords();
			var targetSet:Map<String, Bool> = [];
			for (entry in canonicalTargets)
				targetSet.set(entry.target.canonicalName, true);

			try {
				// Its callers were typed as calling a pure function: they are as long as it still is one, which an editor's analysis
				// finds out.
				for (entry in canonicalTargets)
					if (entry.target.bodyChanged && snapshot.purity.pure.exists(entry.target.canonicalName)
						&& (!keepsFailures
						|| !typingSession.functionIsPure(entry.canonical, entry.target.canonicalName))) {
						cleanupTypingBindings(semantic, typingSession, prevDeclTypes);
						return null;
					}
				for (entry in canonicalTargets) {
					if (token != null)
						token.check();
					var target = entry.target;
					var mark = typingSession.checkpoint(), unitOut = typingSession.beginUnit();
					try {
						var typedFn = bodyTyper.typeFunction(entry.canonical, target.owner, target.isStatic);
						typingSession.endUnit(unitOut);
						// No unit typed here is merged into the program's output, whose records hold none of its facts.
						unitOut.records.mergeLintFactsInto(lintRecords);
						typedCount++;
						typedFunctions.push(typedFn);
						retypedFunctions.push(typedFn);
						if (target.bodyChanged)
							retypedNames.push(target.canonicalName);
						// Replace old lambdas originating from this function, then store new ones.
						var existingUnit = writable.units.all.get(typedFn.name);
						var keptOpened = existingUnit != null ? existingUnit.openedStructures : null;
						var keptEnums = existingUnit != null ? existingUnit.enumSpecializations : null;
						var existingIr = existingUnit != null ? existingUnit.ir : null;
						removeOwnedLambdas(writable, target.canonicalName);
						writable.units.setTyped(typedFn.name, typedFn, writable.revision, keptOpened,
							keptEnums);
						if (target.bodyChanged || existingIr == null)
							writable.units.setIrPending(typedFn.name, true);
						var generatedCount = unitOut.closureConversion.generatedFunctionCount();
						for (gi in 0...generatedCount) {
							var gen = unitOut.closureConversion.generatedFunction(gi);
							typedFunctions.push(gen);
							retypedFunctions.push(gen);
							writable.units.setTyped(gen.name, gen, writable.revision);
							writable.units.setIrPending(gen.name, true);
						}
						// Update warnings for this function + its lambdas.
						var fnWarnings:Array<Diagnostic> = [];
						if (typedFn.warnings != null)
							for (w in typedFn.warnings)
								fnWarnings.push(w);
						for (gi in 0...generatedCount) {
							var gen = unitOut.closureConversion.generatedFunction(gi);
							if (gen.warnings != null)
								for (w in gen.warnings)
									fnWarnings.push(w);
						}
						if (fnWarnings.length > 0)
							writable.typingWarnings.set(target.canonicalName, fnWarnings);
						else
							writable.typingWarnings.remove(target.canonicalName);
					} catch (error:CompileError)
						typingSession.recover(mark, error);
				}
				// A body with null-safety errors types: they are the session's findings, not a failure of `typeFunction`.
				recoveredErrors = typingSession.takeRecoveredErrors();
				// What the editor indexes of the bodies that failed (`TypingSession.typePartialBodies`).
				if (recoveredErrors.length > 0)
					partial = typingSession.typePartialBodies();
			} catch (error:Exception) {
				cleanupTypingBindings(semantic, typingSession, prevDeclTypes);
				if (PeakProbe.on())
					PeakProbe.mark("fast-type-done", "typed=" + typedCount);
				if (error is compiler.core.CancellationError)
					throw error;
				// Unexpected typing condition (e.g. generic/dynamic edge case): fall back cleanly to full frontend.
				return null;
			}
			cleanupTypingBindings(semantic, typingSession, prevDeclTypes);
			// A callee whose inferred signature no module keeps: only the full frontend types its body for one.
			if (declTypes != null && declTypes.unanswered)
				return null;
			if (typingSession.recordsUnitLintFacts) {
				var lintUnits = lintRecords.lintFacts().byUnit();
				for (fn in retypedFunctions)
					if (fn.releasedReaches == null)
						writable.units.setLintFacts(fn.name,
							lintUnits.get(fn.name));
			}
			if (PeakProbe.on())
				PeakProbe.mark("fast-type-done", "typed=" + typedCount);

			// A source the parser repaired fails with its syntax errors first (`ModuleState.syntaxRepairs`).
			if (writable.syntaxRepairs.length > 0)
				recoveredErrors = writable.syntaxRepairs.concat(recoveredErrors);
			// Collect diagnostics (parse warnings + typing warnings + tolerated diagnostics + recovered errors).
			var allDiagnostics:Array<Diagnostic> = [];
			for (w in writable.parseWarnings)
				allDiagnostics.push(w);
			for (warnings in writable.typingWarnings)
				for (w in warnings)
					allDiagnostics.push(w);
			if (localTolerated != null)
				for (d in localTolerated)
					allDiagnostics.push(d);
			if (keepsFailures) {
				context.moduleAnalyzer.suggestImports(recoveredErrors.concat(localTolerated ?? []));
				for (d in recoveredErrors)
					if (allDiagnostics.indexOf(d) < 0)
						allDiagnostics.push(d);
				// Errors in no body of the module leave nothing to type again: the full analysis tells of them.
				writable.failedBodies = FailedBodies.inModule(writable, allDiagnostics);
				if (writable.failedBodies == null)
					return null;
				if (Maps.isEmpty(writable.failedBodies))
					writable.failedBodies = null;
				replaceTolerated(semantic, targetSet, localTolerated ?? [], localToleratedIn ?? []);
				// What the bodies that failed give as far as they type stands for them, as after a full analysis.
				for (fn in partial) {
					if (fn.origin == null)
						removeOwnedLambdas(writable, fn.name);
					writable.units.setTyped(fn.name, fn, writable.revision);
				}
				// One that gives nothing leaves none of its earlier text behind.
				for (name in targetSet.keys()) {
					var unit = writable.units.all.get(name);
					if (unit != null && unit.typedAt != writable.revision) {
						removeOwnedLambdas(writable, name);
						writable.units.removeFunction(name);
					}
				}
			} else if (recoveredErrors.length > 0) {
				context.moduleAnalyzer.suggestImports(recoveredErrors);
				for (d in recoveredErrors)
					allDiagnostics.push(d);
				// Publish error diagnostics + recovered semantic model onto live compiler module state, matching normal catch path.
				var liveState = compiler.modules.get(dirtyState.name);
				if (liveState != null) {
					liveState.diagnostics = allDiagnostics;
					if (indexSemantics && newModel != null) {
						newModel.index.indexTypeReferences(snapshot.semanticWorkspace.resolveTypeSymbolId, token);
						var found = typedFunctions.concat(partial), indexed:Map<String, Bool> = [];
						for (fn in found) {
							newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
								snapshot.semanticWorkspace.resolveEnumCaseId, token);
							indexed.set(fn.name, true);
						}
						// The bodies not typed again are as the last analysis left them; a target that failed is in `partial`.
						if (indexedBodyModules == null || indexedBodyModules.exists(dirtyState.name))
							for (name => unit in writable.units.all) {
								var fn = unit.typed;
								if (fn != null && fn.releasedReaches == null && !indexed.exists(name)
									&& !FrontendTypingPhase.selectedOrigin(fn, targetSet, writable.units, 0))
									newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
										snapshot.semanticWorkspace.resolveEnumCaseId, token);
							}
						liveState.recoveredAst = newAst;
						liveState.recoveredTokens = writable.tokens;
						liveState.recoveredSemanticModel = newModel;
					}
				}
				if (readsBodies)
					throw new TypingFailure(recoveredErrors, typedFunctions, [], [], [], [], [], [], partial);
				throw new CompileError(recoveredErrors[0], recoveredErrors.slice(1));
			}
			writable.diagnostics = allDiagnostics;
		} else {
			// Whitespace/comment-only edit with no shifted functions: keep existing warnings.
			var allDiagnostics:Array<Diagnostic> = [];
			for (w in writable.parseWarnings)
				allDiagnostics.push(w);
			for (warnings in writable.typingWarnings)
				for (w in warnings)
					allDiagnostics.push(w);
			for (repair in writable.syntaxRepairs)
				allDiagnostics.push(repair);
			writable.diagnostics = allDiagnostics;
		}

		// Index declarations + type references + the newly typed function(s) into writable.semanticModel.
		// Because no declarations changed in any module, snapshot.semanticWorkspace's resolution cache remains 100% valid!
		// Leave untouched functions of dirtyState in writable.unindexedBodies when selective body indexing is active
		// so single-file edits on large modules (e.g. 3,500 lines) avoid re-indexing 150+ untouched methods per keystroke.
		if (indexSemantics && newModel != null) {
			newModel.index.indexTypeReferences(snapshot.semanticWorkspace.resolveTypeSymbolId, token);
			var indexedNow:Map<String, Bool> = [];
			var indexAllBodies = indexedBodyModules == null;
			for (fn in typedFunctions.concat(partial)) {
				newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
					snapshot.semanticWorkspace.resolveEnumCaseId, token);
				indexedNow.set(fn.name, true);
			}
			writable.clearUnindexedBodies();
			for (name => unit in writable.units.all) {
				var fn = unit.typed;
				if (fn == null || indexedNow.exists(name))
					continue;
				if (indexAllBodies)
					newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
						snapshot.semanticWorkspace.resolveEnumCaseId, token);
				else if (context.session != null)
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
		writable.commitLastGood();
		snapshot.modules.set(dirtyState.name, writable);
		if (retypedNames.length > 0) {
			var tracked = snapshot.fastBodyRetypedUnits.get(dirtyState.name);
			if (tracked == null) {
				tracked = [];
				snapshot.fastBodyRetypedUnits.set(dirtyState.name, tracked);
			}
			for (name in retypedNames)
				tracked.set(name, true);
		}
		retireFastSupersededSource(snapshot, dirtyState.name,
			oldModel == null ? null : oldModel.declarations.fallbackSpan.file, writable.source);

		var diagnosticModules:Array<String> = [];
		if ((previousDiagnostics.length > 0 || writable.diagnostics.length > 0)
			&& diagnosticFingerprint(previousDiagnostics) != diagnosticFingerprint(writable.diagnostics))
			diagnosticModules.push(dirtyState.name);
		if (PeakProbe.on())
			PeakProbe.mark("lsp-fast-body", dirtyState.name + " targets=" + targets.length + " typed=" + typedCount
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

	/**
	 * In-place single-file class-member fast path for warm LSP signature edits (e.g., adding/removing/changing fields
	 * or methods on a shared class like `Holder<T>`). Patches `DeclarationIndex` and `SemanticProgram` in place for
	 * the edited module's classes, updates `DeclarationPrints` to find exact affected units via `DeclarationFacts`,
	 * synchronously re-types only the edited module's changed members + the requested open module's affected/failed
	 * bodies, and defers any invalidated bodies in closed modules via `ModuleState.deferredBodies`.
	 */
	function trySingleFileClassMemberFastPath(snapshot:SessionState, programNames:ProgramNames,
			semantic:compiler.semantic.SemanticProgram, typedDeclarations:TypedDeclarations,
			dirtyState:ModuleState, writable:ModuleState, context:CompilationContext,
			startedAt:Float):Null<AnalysisResult> {
		if (semantic.isLazy || semantic.toleratesInDeclarations()
			|| semantic.declarations.revision != semantic.declarationsRevision)
			return null;
		var facts = snapshot.declarationFacts;
		if (facts.declarationsChangedAt > snapshot.semanticProgramAt)
			return null;
		var oldAst = dirtyState.lastGoodAst,
			newAst = writable.ast,
			oldModel = dirtyState.lastGoodSemanticModel,
			newModel = writable.semanticModel;
		if (oldAst == null || newAst == null || oldModel == null || newModel == null)
			return null;
		if (dirtyState.source.text.contains("@:noGc") || writable.source.text.contains("@:noGc"))
			return null;
		var dirtyAgain = bodiesTypedAgain(semantic, dirtyState);
		if (dirtyAgain == null)
			return null;
		var diff = diffClassMembersOnly(dirtyState.name, oldAst, newAst, snapshot.purity, dirtyAgain);
		if (diff == null)
			return null;

		var index = programNames.index(),
			packageName = newAst.packageName,
			importedTypes = SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(newAst.imports),
				programNames.otherNameTargets),
			packageTypes = packageName == null ? null : index.visibleTypes(packageName),
			aliasRevision = snapshot.lastBuild.aliasUniverseRevision;
		var built = SemanticAssembly.canonicalizeSingleModule(dirtyState.name, newAst, importedTypes, packageTypes,
			writable.leftOut, writable.revision, programNames, index, aliasRevision);
		if (built.classes.length != oldAst.classes.length)
			return null;

		var patches:Array<{index:Int, prev:AstClass, next:AstClass, raw:AstClass}> = [];
		var patchedClassByName:Map<String, AstClass> = [];
		for (cls in built.classes) {
			var pos = semantic.classPosition(cls.name);
			if (pos == null)
				return null;
			var prev = semantic.program.classes[pos];
			var next = AccessorSignatures.classWithPropertyTypes(cls);
			if (prev.name != next.name || !CanonicalDigest.sameClassHeaders(prev, next))
				return null;
			patches.push({index: pos, prev: prev, next: next, raw: cls});
			patchedClassByName.set(next.name, next);
		}
		if (patches.length == 0)
			return null;

		var dirtyId = snapshot.inputs.moduleId(dirtyState.name);
		var previousCanonical = snapshot.canonicalModules.kept(dirtyId);
		var beforePrints = facts.prints.of(dirtyState.name) ?? facts.prints.validationOf(dirtyState.name);
		if (previousCanonical == null || beforePrints == null)
			return null;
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
		facts.beginBuild(false);
		var patched:Null<{rollback:() -> Void, commit:() -> Void}> = null;
		var prevDeclTypes = semantic.declarations.types;
		var activeSession:Null<TypingSession> = null;
		function rollbackAll():Void {
			var sessionToClean = activeSession;
			if (sessionToClean != null) {
				activeSession = null;
				cleanupTypingBindings(semantic, sessionToClean, prevDeclTypes);
			} else {
				semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
				semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
				semantic.declarations.bindReads(null);
				semantic.declarations.bindTypes(prevDeclTypes);
			}
			var patchToUndo = patched;
			if (patchToUndo != null) {
				patched = null;
				patchToUndo.rollback();
			}
			snapshot.queries.rollBack(snapshot.committed, true);
		}

		function bail():Null<AnalysisResult> {
			rollbackAll();
			return null;
		}

		try {
			snapshot.canonicalModules.put(snapshot.queries, dirtyId, built, canonicalReads);
			var printsUpdate = DeclarationPrints.update(facts, beforePrints, built.contribution(), sameScope,
				writable.source);
			facts.prints.set(dirtyState.name, printsUpdate.prints, printReads);
			var affectedIds = facts.unitsReading(changePointBefore);
			if (affectedIds == null)
				return bail();

			var checkedModules:Array<String> = [dirtyState.name];
			var checkedSet:Map<String, Bool> = [dirtyState.name => true];
			if (entryModule != ModuleReachability.NO_ENTRY && !checkedSet.exists(entryModule)) {
				checkedModules.push(entryModule);
				checkedSet.set(entryModule, true);
			}
			for (root in roots)
				if (!checkedSet.exists(root)) {
					checkedModules.push(root);
					checkedSet.set(root, true);
				}

			var checkedAffectedByModule:Map<String, Map<String, Bool>> = [];
			var deferredByModule:Map<String, Map<String, Bool>> = [];
			var affectedUnitIds:Map<Int, Bool> = [];
			function addUnitTo(table:Map<String, Map<String, Bool>>, modName:String, unitName:String):Void {
				var bucket = table.get(modName);
				if (bucket == null) {
					bucket = [];
					table.set(modName, bucket);
				}
				bucket.set(unitName, true);
			}
			for (id in affectedIds) {
				affectedUnitIds.set(id, true);
				var record = facts.unitRecord(id);
				if (record == null)
					continue;
				var unitName = facts.name(id);
				switch UnitKind.of(unitName) {
					case Declaration:
						if (record.module != dirtyState.name) {
							rollbackAll();
							return null;
						}
					case OwnerSpecialization | Specialization:
					// Leave specialization records at their prior revision so full builds re-check if needed;
					// `affectedUnitIds` ensures `skipValidatedSpecialization` will not skip them here.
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
								addUnitTo(deferredByModule, record.module, unitName);
						}
				}
			}
			for (modName => units in snapshot.fastBodyRetypedUnits)
				for (unitName in units.keys())
					if (checkedSet.exists(modName))
						addUnitTo(checkedAffectedByModule, modName, unitName);
					else
						addUnitTo(deferredByModule, modName, unitName);

			var reads = new DeclarationReads(facts, false);
			patched = try semantic.patchClassesInPlace(patches, {reads: reads, kept: (_, _) -> false, verify: false})
				catch (_:Exception) {
					rollbackAll();
					return null;
				};
			if (patched == null) {
				rollbackAll();
				return null;
			}

			var newModKeys = new compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys(built.classes,
				built.abstracts, built.enums, built.interfaces, built.programFunctions);
			snapshot.declarationKeys.put(snapshot.queries, dirtyId, newModKeys);
			var cachedKeys = semantic.fastDeclarationKeys;
			if (cachedKeys == null) {
				var moduleKeys:Array<compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys> = [];
				for (name in programNames.moduleOrder) {
					var keys = snapshot.declarationKeys.kept(snapshot.inputs.moduleId(name));
					if (keys != null)
						moduleKeys.push(keys);
				}
				cachedKeys = new compiler.types.typing.DeclarationKeys(semantic, moduleKeys);
				semantic.fastDeclarationKeys = cachedKeys;
			} else
				cachedKeys.updateModule(oldModel.declarations.fallbackSpan.file, newModKeys);

			// Prepare target functions for every checked module outside dirtyState (entryModule + roots).
			var modWork:Array<{
				name:String,
				previous:ModuleState,
				writable:ModuleState,
				ast:AstProgram,
				targets:Array<{target:FastBodyTarget, canonical:AstFunction}>,
				typedFunctions:Array<TypedFunction>,
				partial:Array<TypedFunction>
			}> = [];
			var bodyBuilder = new AstBodyBuilder();
			for (modName in checkedModules) {
				if (modName == dirtyState.name)
					continue;
				var modState = snapshot.modules.get(modName);
				if (modState == null || hasReleasedUnits(modState, readsBodies)) {
					rollbackAll();
					return null;
				}
				var modAgain = bodiesTypedAgain(semantic, modState);
				if (modAgain == null) {
					rollbackAll();
					return null;
				}
				var wanted:Map<String, Bool> = [];
				for (u in modAgain.keys())
					wanted.set(u, true);
				var modAffected = checkedAffectedByModule.get(modName);
				if (modAffected != null)
					for (u in modAffected.keys())
						wanted.set(u, true);
				if (Maps.isEmpty(wanted))
					continue;
				var modAst = modState.ast ?? modState.lastGoodAst;
				if (modAst == null) {
					rollbackAll();
					return null;
				}
				var normalized:Map<String, Bool> = [];
				for (u in wanted.keys()) {
					var existing = modState.units.all.get(u);
					var origin = existing != null && existing.typed != null && existing.typed.origin != null
						? existing.typed.origin : LambdaName.outermost(u);
					normalized.set(origin, true);
				}
				var resolved = resolveModuleBodyTargets(modName, modAst, snapshot.purity, normalized);
				if (resolved == null) {
					rollbackAll();
					return null;
				}
				var modPkg = modAst.packageName;
				var modScope = new ModuleScope(modName, modAst,
					SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(modAst.imports),
					programNames.otherNameTargets),
					modPkg == null ? null : index.visibleTypes(modPkg), modState.leftOut, programNames, index);
				var modCanonicalTargets:Array<{target:FastBodyTarget, canonical:AstFunction}> = [];
				for (target in resolved) {
					var classDecl = target.classDecl;
					var canonical = ModuleCanonicalizer.canonicalFunction(target.fn, modName, modScope.locals,
						target.owner == null ? null : target.canonicalName,
						classDecl == null ? modScope.aliases : modScope.ofClass(classDecl), bodyBuilder);
					if (target.owner != null)
						canonical = AstFunctions.withName(canonical, target.fn.name);
					cachedKeys.registerKnown(canonical, target.canonicalName, false);
					modCanonicalTargets.push({target: target, canonical: canonical});
				}
				modWork.push({
					name: modName,
					previous: modState,
					writable: modState.copy(),
					ast: modAst,
					targets: modCanonicalTargets,
					typedFunctions: [],
					partial: []
				});
			}

			// Canonicalize dirtyState's changed/affected methods (from `built.classes` directly!).
			var dirtyMethodTargets:Array<{target:FastBodyTarget, canonical:AstFunction}> = [];
			var dirtyGenericChecks:Array<{key:String, fn:AstFunction, owner:String, isStatic:Bool}> = [];
			var dirtyAffected = checkedAffectedByModule.get(dirtyState.name);
			var dirtyWanted:Map<String, Bool> = [for (t in diff.changedMethods) t.canonicalName => true];
			var dirtyChangedSet:Map<String, Bool> = [for (t in diff.changedMethods) t.canonicalName => true];
			if (dirtyAffected != null)
				for (u in dirtyAffected.keys()) {
					var existing = writable.units.all.get(u);
					var origin = existing != null && existing.typed != null && existing.typed.origin != null
						? existing.typed.origin : LambdaName.outermost(u);
					if (UnitKind.of(origin) != Initializer && UnitKind.of(origin) != Declaration)
						dirtyWanted.set(origin, true);
				}
			for (canonicalCls in built.classes) {
				var ownerTypeParams = canonicalCls.typeParameters.length;
				for (m in canonicalCls.methods) {
					var qn = canonicalCls.name + "." + m.name;
					if (!dirtyWanted.exists(qn))
						continue;
					if (m.isInline == true || m.isExtern == true || AstFunctions.leavesSignatureToInference(m))
						return bail();
					var isGenericMethod = ownerTypeParams > 0
						|| (m.typeParameters != null && m.typeParameters.length > 0);
					if (isGenericMethod) {
						dirtyGenericChecks.push({
							key: qn,
							fn: m,
							owner: canonicalCls.name,
							isStatic: m.isStatic
						});
						continue;
					}
					if (m.name == "new" && dirtyChangedSet.exists(qn))
						return bail();
					dirtyMethodTargets.push({
						target: {
							canonicalName: qn,
							owner: canonicalCls.name,
							isStatic: m.isStatic,
							classDecl: canonicalCls,
							fn: m,
							bodyChanged: true,
							shiftDelta: 0,
							oldFile: null
						},
						canonical: m
					});
				}
			}

			// Preserve inferred field types & signatures for unchanged declarations in dirtyState.
			for (key => type in oldModel.index.inferredFieldTypes)
				newModel.index.inferredFieldTypes.set(key, type);
			for (key => sig in oldModel.index.inferredSignatures)
				newModel.index.inferredSignatures.set(key, sig);

			// Clean removed methods and field initializer warnings/records on dirtyState.
			for (removed in diff.removedMethods) {
				removeOwnedLambdas(writable, removed);
				writable.units.removeFunction(removed);
				writable.typingWarnings.remove(removed);
				var rid = facts.existing(FactAspect.Unit, removed);
				if (rid >= 0)
					facts.removeUnit(rid);
			}
			for (removedInit in diff.removedFieldInits) {
				writable.typingWarnings.remove(removedInit);
				var rid = facts.existing(FactAspect.Unit, removedInit);
				if (rid >= 0)
					facts.removeUnit(rid);
			}

			// Shift purely byte-shifted unchanged methods in dirtyState.
			var dirtyTypedFunctions:Array<TypedFunction> = [];
			var dirtyRetypedFunctions:Array<TypedFunction> = [];
			for (target in diff.shiftedMethods) {
				if (dirtyChangedSet.exists(target.canonicalName))
					continue;
				var oldFile = target.oldFile;
				if (target.shiftDelta != 0 && oldFile != null) {
					var existingUnit = writable.units.all.get(target.canonicalName);
					var existingFn = existingUnit == null ? null : existingUnit.typed;
					if (existingUnit != null && existingFn != null && existingFn.body != null
						&& existingFn.releasedReaches == null && existingUnit.lintFacts == null
						&& existingFn.span.file.path == oldFile.path
						&& existingFn.span.start + target.shiftDelta == target.fn.span.start) {
						var shiftedFn = shiftTypedFunction(existingFn, oldFile, writable.source, target.shiftDelta);
						writable.units.setTyped(shiftedFn.name, shiftedFn, writable.revision,
							existingUnit.openedStructures, existingUnit.enumSpecializations);
						dirtyTypedFunctions.push(shiftedFn);
						var ownedLambdas:Array<{
							name:String,
							fn:TypedFunction,
							opened:Null<Map<String, Bool>>,
							enums:Null<Map<String, Bool>>
						}> = [];
						for (unitName => unit in writable.units.all) {
							var lfn = unit.typed;
							if (lfn != null && lfn.origin == target.canonicalName && unitName != target.canonicalName
								&& lfn.body != null && lfn.releasedReaches == null)
								ownedLambdas.push({
									name: unitName,
									fn: lfn,
									opened: unit.openedStructures,
									enums: unit.enumSpecializations
								});
						}
						for (entry in ownedLambdas) {
							var shiftedLambda = shiftTypedFunction(entry.fn, oldFile, writable.source,
								target.shiftDelta);
							writable.units.setTyped(entry.name, shiftedLambda, writable.revision, entry.opened,
								entry.enums);
							dirtyTypedFunctions.push(shiftedLambda);
						}
						var prevWarnings = writable.typingWarnings.get(target.canonicalName);
						if (prevWarnings != null && prevWarnings.length > 0)
							writable.typingWarnings.set(target.canonicalName, [
								for (w in prevWarnings)
									shiftDiagnostic(w, oldFile, writable.source, target.shiftDelta)
							]);
					}
				}
			}

			var typingSession = new TypingSession(context.natives.signatures(), snapshot.genericSpecializations.copy(),
				context.nativeLayoutTarget());
			activeSession = typingSession;
			typingSession.recordsLambdaTrailingValues = context.options.lambdaTrailingValues;
			typingSession.nullSafety.rules = context.options.nullSafety;
			typingSession.keepsCheckedBodies = true;
			typingSession.keepsPartialBodies = true;
			typingSession.recordsUnitLintFacts = context.session != null;
			typingSession.skipValidatedSpecialization = (origin, specName) -> {
				var id = facts.existing(FactAspect.Unit, specName);
				if (id < 0 || affectedUnitIds.exists(id))
					return false;
				return facts.unitRecord(id) != null;
			};
			var bodyTyper = BodyTyper.fromSession(typingSession);

			var prevSourcePackages = new compiler.SourcePackages(context.options.sourcePackages);
			var localTolerated:Array<Diagnostic> = [];
			var localToleratedIn:Array<Null<String>> = [];
			semantic.declarations.bindSourcePackages(prevSourcePackages);
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(localTolerated, localToleratedIn);
			semantic.declarations.bindReads(reads);
			typingSession.bindSemantic(semantic, bodyTyper.defaultValueType, null, null, false, cachedKeys);
			typingSession.bindNominalDeclarations();
			typingSession.noReturnFunctions = snapshot.purity.noReturn;
			typingSession.usePureFunctions(snapshot.purity.pure, () -> snapshot.purity.currentTables(), false);

			var declTypes = typingSession.types;
			if (declTypes != null && !Maps.isEmpty(programNames.inferredDeclarations)) {
				var cachedInferred = semantic.fastInferredSignatures;
				var inferredByKey:Map<String, compiler.types.DeclarationTypes.InferredSignature>;
				if (cachedInferred == null) {
					inferredByKey = [];
					for (modState in snapshot.modules) {
						var record = modState.sessionRecord;
						if (record != null)
							for (key => sig in record.inferredSignatures)
								inferredByKey.set(key, sig);
					}
					semantic.fastInferredSignatures = inferredByKey;
				} else
					inferredByKey = cachedInferred;
				if (!Maps.isEmpty(inferredByKey))
					declTypes.seedFunctions(key -> inferredByKey.get(key), [], false);
				var cachedFields = semantic.fastInferredFields;
				var inferredFields:Map<String, compiler.types.Type.CompilerType>;
				if (cachedFields == null) {
					inferredFields = [];
					for (cls in typedDeclarations.classes)
						for (field in cls.fields) {
							var key = cls.name + "." + field.name;
							if (programNames.inferredDeclarations.exists(key))
								inferredFields.set(key, field.type);
						}
					semantic.fastInferredFields = inferredFields;
				} else
					inferredFields = cachedFields;
				for (key => fieldType in inferredFields)
					declTypes.seedField(key, fieldType);
			}

			// Type-check added/changed field initializers on dirtyState; any error rolls back to full frontend.
			for (ft in diff.changedFields) {
				if (token != null)
					token.check();
				var cls = patchedClassByName.get(ft.className);
				if (cls == null) {
					rollbackAll();
					return null;
				}
				var astField:Null<AstField> = null;
				for (f in cls.fields)
					if (f.name == ft.fieldName) {
						astField = f;
						break;
					}
				if (astField == null || astField.initializer == null)
					continue;
				var isGeneric = cls.typeParameters.length > 0;
				var subst = isGeneric && !astField.isStatic
					? BodyTyper.declarationTypeSubstitutions(cls.name, cls.typeParameters)
					: typingSession.representation.erasedNominalSubstitutions(cls.name);
				var fieldType = typingSession.types == null ? null : typingSession.types.fieldType(cls.name, astField,
					subst);
				if (fieldType == null) {
					rollbackAll();
					return null;
				}
				var initUnit = UnitKind.initializer(cls.name, astField.name);
				var bodyCtx = bodyTyper.enterBody(initUnit, subst, cls.name);
				bodyCtx.memberInitializer = !astField.isStatic;
				var initScope = new Scope();
				if (!astField.isStatic)
					initScope.defineReceiver(typingSession.representation.receiverType(cls.name, subst),
						astField.span);
				try {
					bodyTyper.typeFieldInitializer(astField, initScope, fieldType,
						astField.isStatic
						? 'static field "${cls.name}.${astField.name}"' : 'field "${cls.name}.${astField.name}"');
					bodyTyper.leaveBody(bodyCtx);
				} catch (err:Exception) {
					bodyTyper.leaveBody(bodyCtx);
					if (err is compiler.core.CancellationError) {
						rollbackAll();
						throw err;
					}
					rollbackAll();
					return null;
				}
				if (bodyCtx.warnings.length > 0)
					writable.typingWarnings.set(initUnit, bodyCtx.warnings);
				else
					writable.typingWarnings.remove(initUnit);
			}

			var retypedNames:Array<String> = [];
			var typedCount = 0;
			var allTargetSet:Map<String, Bool> = [];
			var unitOwnerModule:Map<String, String> = [];
			var dirtyLintRecords = new UnitRecords();

			function typeTargetList(modName:String, modWritable:ModuleState,
					targets:Array<{target:FastBodyTarget, canonical:AstFunction}>,
					outTyped:Array<TypedFunction>, lintRecords:UnitRecords,
					?outRetyped:Array<TypedFunction>):Void {
				for (entry in targets) {
					if (token != null)
						token.check();
					var target = entry.target;
					allTargetSet.set(target.canonicalName, true);
					unitOwnerModule.set(target.canonicalName, modName);
					var mark = typingSession.checkpoint(), unitOut = typingSession.beginUnit();
					try {
						var typedFn = bodyTyper.typeFunction(entry.canonical, target.owner, target.isStatic);
						typingSession.endUnit(unitOut);
						unitOut.records.mergeLintFactsInto(lintRecords);
						typedCount++;
						outTyped.push(typedFn);
						if (outRetyped != null)
							outRetyped.push(typedFn);
						retypedNames.push(target.canonicalName);
						var existingUnit = modWritable.units.all.get(typedFn.name);
						var keptOpened = existingUnit != null ? existingUnit.openedStructures : null;
						var keptEnums = existingUnit != null ? existingUnit.enumSpecializations : null;
						removeOwnedLambdas(modWritable, target.canonicalName);
						modWritable.units.setTyped(typedFn.name, typedFn, modWritable.revision, keptOpened,
							keptEnums);
						modWritable.units.setIrPending(typedFn.name, true);
						var generatedCount = unitOut.closureConversion.generatedFunctionCount();
						for (gi in 0...generatedCount) {
							var gen = unitOut.closureConversion.generatedFunction(gi);
							outTyped.push(gen);
							if (outRetyped != null)
								outRetyped.push(gen);
							unitOwnerModule.set(gen.name, modName);
							modWritable.units.setTyped(gen.name, gen, modWritable.revision);
							modWritable.units.setIrPending(gen.name, true);
						}
						var fnWarnings:Array<Diagnostic> = [];
						if (typedFn.warnings != null)
							for (w in typedFn.warnings)
								fnWarnings.push(w);
						for (gi in 0...generatedCount) {
							var gen = unitOut.closureConversion.generatedFunction(gi);
							if (gen.warnings != null)
								for (w in gen.warnings)
									fnWarnings.push(w);
						}
						if (fnWarnings.length > 0)
							modWritable.typingWarnings.set(target.canonicalName, fnWarnings);
						else
							modWritable.typingWarnings.remove(target.canonicalName);
					} catch (error:CompileError)
						typingSession.recover(mark, error);
				}
			}

			// Check affected unchanged generic methods on dirtyState (e.g., Holder<T>.new / Holder<T>.map) in their own type parameters.
			for (gc in dirtyGenericChecks) {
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

			// Verify any pure function in `modWork` is still pure against the patched class members.
			for (mw in modWork)
				for (entry in mw.targets)
					if (snapshot.purity.pure.exists(entry.target.canonicalName)
						&& !typingSession.functionIsPure(entry.canonical, entry.target.canonicalName))
						return bail();

			typeTargetList(dirtyState.name, writable, dirtyMethodTargets, dirtyTypedFunctions, dirtyLintRecords,
				dirtyRetypedFunctions);
			var modLintRecords:Array<UnitRecords> = [];
			for (mw in modWork) {
				var lr = new UnitRecords();
				modLintRecords.push(lr);
				typeTargetList(mw.name, mw.writable, mw.targets, mw.typedFunctions, lr);
			}

			var recoveredErrors = typingSession.takeRecoveredErrors();
			var allPartial:Array<TypedFunction> = recoveredErrors.length > 0
				? typingSession.typePartialBodies() : [];

			cleanupTypingBindings(semantic, typingSession, prevDeclTypes);
			activeSession = null;
			if (declTypes != null && declTypes.unanswered) {
				rollbackAll();
				return null;
			}

			if (typingSession.recordsUnitLintFacts) {
				var dLint = dirtyLintRecords.lintFacts().byUnit();
				for (fn in dirtyRetypedFunctions)
					if (fn.releasedReaches == null)
						writable.units.setLintFacts(fn.name, dLint.get(fn.name));
				for (i in 0...modWork.length) {
					var mw = modWork[i];
					var mLint = modLintRecords[i].lintFacts().byUnit();
					for (fn in mw.typedFunctions)
						if (fn.releasedReaches == null)
							mw.writable.units.setLintFacts(fn.name, mLint.get(fn.name));
				}
			}

			// Distribute recovered errors, tolerated diagnostics, and partial bodies by module path.
			context.moduleAnalyzer.suggestImports(recoveredErrors.concat(localTolerated));
			var errorsByPath:Map<String, Array<Diagnostic>> = [];
			for (d in recoveredErrors) {
				var list = errorsByPath.get(d.span.file.path);
				if (list == null) {
					list = [];
					errorsByPath.set(d.span.file.path, list);
				}
				list.push(d);
			}
			var toleratedByPath:Map<String, Array<Diagnostic>> = [];
			for (d in localTolerated) {
				var list = toleratedByPath.get(d.span.file.path);
				if (list == null) {
					list = [];
					toleratedByPath.set(d.span.file.path, list);
				}
				list.push(d);
			}
			// Verify every error belongs to one of the checked modules; otherwise fall back to full frontend.
			var checkedPathSet:Map<String, Bool> = [writable.source.path => true];
			for (mw in modWork)
				checkedPathSet.set(mw.writable.source.path, true);
			for (path in errorsByPath.keys())
				if (!checkedPathSet.exists(path)) {
					rollbackAll();
					return null;
				}
			for (path in toleratedByPath.keys())
				if (!checkedPathSet.exists(path)) {
					rollbackAll();
					return null;
				}

			function finalizeModuleDiagnostics(modWritable:ModuleState, modTargetNames:Map<String, Bool>,
					modPartial:Array<TypedFunction>):Bool {
				var allDiagnostics:Array<Diagnostic> = [];
				for (w in modWritable.parseWarnings)
					allDiagnostics.push(w);
				for (warnings in modWritable.typingWarnings)
					for (w in warnings)
						allDiagnostics.push(w);
				var tol = toleratedByPath.get(modWritable.source.path);
				if (tol != null)
					for (d in tol)
						allDiagnostics.push(d);
				var errs = errorsByPath.get(modWritable.source.path);
				if (errs != null)
					for (d in errs)
						if (allDiagnostics.indexOf(d) < 0)
							allDiagnostics.push(d);
				modWritable.failedBodies = FailedBodies.inModule(modWritable, allDiagnostics);
				if (modWritable.failedBodies == null)
					return false;
				if (Maps.isEmpty(modWritable.failedBodies))
					modWritable.failedBodies = null;
				for (fn in modPartial) {
					if (fn.origin == null)
						removeOwnedLambdas(modWritable, fn.name);
					modWritable.units.setTyped(fn.name, fn, modWritable.revision);
				}
				for (name in modTargetNames.keys()) {
					var unit = modWritable.units.all.get(name);
					if (unit != null && unit.typedAt != modWritable.revision) {
						removeOwnedLambdas(modWritable, name);
						modWritable.units.removeFunction(name);
					}
				}
				modWritable.diagnostics = allDiagnostics;
				return true;
			}

			var dirtyPartial:Array<TypedFunction> = [];
			for (fn in allPartial) {
				var ownerMod = unitOwnerModule.get(fn.name)
					?? (fn.origin == null ? null : unitOwnerModule.get(fn.origin));
				if (ownerMod == dirtyState.name)
					dirtyPartial.push(fn);
				else
					for (mw in modWork)
						if (mw.name == ownerMod) {
							mw.partial.push(fn);
							break;
						}
			}

			var dirtyTargetNames:Map<String, Bool> = [for (e in dirtyMethodTargets) e.target.canonicalName => true];
			if (!finalizeModuleDiagnostics(writable, dirtyTargetNames, dirtyPartial)) {
				rollbackAll();
				return null;
			}
			for (mw in modWork) {
				var modTargetNames:Map<String, Bool> = [for (e in mw.targets) e.target.canonicalName => true];
				if (!finalizeModuleDiagnostics(mw.writable, modTargetNames, mw.partial)) {
					rollbackAll();
					return null;
				}
			}

			// Publish DeclarationReads for re-typed units (skipping Declaration units so full builds refresh TypedClass).
			for (unit => read in reads.units) {
				if (UnitKind.of(unit) == Declaration)
					continue;
				var modName = unitOwnerModule.get(unit);
				if (modName == null && UnitKind.of(unit) == Initializer)
					modName = dirtyState.name;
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

			// Commit the transaction & patched semantic program!
			replaceTolerated(semantic, allTargetSet, localTolerated, localToleratedIn);
			var patchToCommit = patched;
			patched = null;
			if (patchToCommit != null)
				patchToCommit.commit();
			snapshot.semanticProgramAt = facts.revision;
			snapshot.sessionScope.assemblySnapshot = null;
			snapshot.sessionScope.registrationSummary = null;
			snapshot.sessionScope.unitCheck = null;
			snapshot.committed = snapshot.queries.commit();
			snapshot.queries.keepRollbackTo(snapshot.committed);
			snapshot.fastBodyRetypedUnits = [];

			// Rebuild SemanticModels for retyped checked modules and publish into snapshot.modules BEFORE resolving symbols.
			for (mw in modWork) {
				var prevMod = mw.writable.semanticModel;
				mw.writable.semanticModel = new SemanticModel(mw.ast, mw.writable.source, mw.writable.name,
					mw.writable.revision, mw.writable.keptTokens(),
					prevMod == null ? null : prevMod.declarationsFor(mw.ast, mw.writable.revision));
				mw.writable.clearUnindexedBodies();
			}
			snapshot.modules.set(dirtyState.name, writable);
			for (mw in modWork)
				snapshot.modules.set(mw.name, mw.writable);
			for (defMod => defUnits in deferredByModule) {
				var defState = snapshot.modules.get(defMod);
				if (defState == null)
					continue;
				var defWritable = defState.copy();
				var merged:Map<String, Bool> = [];
				if (defState.deferredBodies != null)
					for (u in defState.deferredBodies.keys())
						merged.set(u, true);
				for (u in defUnits.keys())
					merged.set(u, true);
				defWritable.deferredBodies = merged;
				snapshot.modules.set(defMod, defWritable);
			}
			snapshot.semanticWorkspace.invalidateResolutionCache();

			function indexCheckedModule(modWritable:ModuleState, typedFns:Array<TypedFunction>,
					partialFns:Array<TypedFunction>):Void {
				var model = modWritable.semanticModel;
				if (model == null)
					return;
				model.index.indexTypeReferences(snapshot.semanticWorkspace.resolveTypeSymbolId, token);
				var indexedNow:Map<String, Bool> = [];
				var indexAllBodies = indexedBodyModules == null;
				for (fn in typedFns.concat(partialFns)) {
					model.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
						snapshot.semanticWorkspace.resolveEnumCaseId, token);
					indexedNow.set(fn.name, true);
				}
				modWritable.clearUnindexedBodies();
				for (name => unit in modWritable.units.all) {
					var fn = unit.typed;
					if (fn == null || indexedNow.exists(name))
						continue;
					if (indexAllBodies)
						model.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
							snapshot.semanticWorkspace.resolveEnumCaseId, token);
					else if (context.session != null)
						context.session.moduleRecord(modWritable).markUnindexedBody(name);
				}
			}

			indexCheckedModule(writable, dirtyTypedFunctions, dirtyPartial);
			writable.commitLastGood();
			for (mw in modWork) {
				indexCheckedModule(mw.writable, mw.typedFunctions, mw.partial);
				mw.writable.commitLastGood();
			}
			retireFastSupersededSource(snapshot, dirtyState.name, oldModel.declarations.fallbackSpan.file,
				writable.source);

			var diagnosticModules:Array<String> = [];
			if ((dirtyState.diagnostics.length > 0 || writable.diagnostics.length > 0)
				&& diagnosticFingerprint(dirtyState.diagnostics) != diagnosticFingerprint(writable.diagnostics))
				diagnosticModules.push(dirtyState.name);
			for (mw in modWork)
				if ((mw.previous.diagnostics.length > 0 || mw.writable.diagnostics.length > 0)
					&& diagnosticFingerprint(mw.previous.diagnostics)
					!= diagnosticFingerprint(mw.writable.diagnostics))
					diagnosticModules.push(mw.name);

			if (PeakProbe.on())
				PeakProbe.mark("lsp-fast-member", dirtyState.name + " typed=" + typedCount + " deferred="
					+ Maps.size(deferredByModule) + " ms=" + Math.round(Clock.unixTime() * 1000.0 - startedAt));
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
		} catch (error:Exception) {
			rollbackAll();
			if (error is compiler.core.CancellationError)
				throw error;
			return null;
		}
	}

	/**
	 * Verifies `newAst` differs from `oldAst` ONLY in class fields/methods (no imports, non-class types, class
	 * headers, constructors, inline/extern/inferred/pure/noReturn/generic-class-method changes).
	 */
	static function diffClassMembersOnly(moduleName:String, oldAst:AstProgram, newAst:AstProgram,
			purity:compiler.semantic.ProgramPurity, again:Map<String, Bool>):Null<ClassMemberDiff> {
		if (oldAst.packageName != newAst.packageName)
			return null;
		if (oldAst.imports.length != newAst.imports.length)
			return null;
		for (i in 0...oldAst.imports.length) {
			var a = oldAst.imports[i], b = newAst.imports[i];
			if (a.path != b.path || a.alias != b.alias)
				return null;
		}
		var oldUsings = oldAst.usings ?? [], newUsings = newAst.usings ?? [];
		if (oldUsings.length != newUsings.length)
			return null;
		for (i in 0...oldUsings.length)
			if (oldUsings[i].path != newUsings[i].path)
				return null;
		if (oldAst.aliases.length != newAst.aliases.length)
			return null;
		for (i in 0...oldAst.aliases.length)
			if (!sameDigest(d -> d.alias(oldAst.aliases[i], PositionsCount.Ignored),
				d -> d.alias(newAst.aliases[i], PositionsCount.Ignored)))
				return null;
		if (oldAst.interfaces.length != newAst.interfaces.length)
			return null;
		for (i in 0...oldAst.interfaces.length)
			if (!sameDigest(d -> d.interfaceDeclaration(oldAst.interfaces[i], PositionsCount.Ignored),
				d -> d.interfaceDeclaration(newAst.interfaces[i], PositionsCount.Ignored)))
				return null;
		if (oldAst.enums.length != newAst.enums.length)
			return null;
		for (i in 0...oldAst.enums.length)
			if (!sameDigest(d -> d.enumDeclaration(oldAst.enums[i], PositionsCount.Ignored),
				d -> d.enumDeclaration(newAst.enums[i], PositionsCount.Ignored)))
				return null;
		if (oldAst.abstracts.length != newAst.abstracts.length)
			return null;
		for (i in 0...oldAst.abstracts.length)
			if (!sameDigest(d -> d.abstractDeclaration(oldAst.abstracts[i], PositionsCount.Ignored),
				d -> d.abstractDeclaration(newAst.abstracts[i], PositionsCount.Ignored)))
				return null;
		var oldDims = oldAst.dimensions ?? [], newDims = newAst.dimensions ?? [];
		if (oldDims.length != newDims.length)
			return null;
		for (i in 0...oldDims.length)
			if (!sameDigest(d -> d.dimensionDeclaration(oldDims[i], PositionsCount.Ignored),
				d -> d.dimensionDeclaration(newDims[i], PositionsCount.Ignored)))
				return null;
		var oldFields = oldAst.fields ?? [], newFields = newAst.fields ?? [];
		if (oldFields.length != newFields.length)
			return null;
		if (oldFields.length > 0
			&& !sameDigest(d -> d.fields(oldFields, PositionsCount.Ignored),
			d -> d.fields(newFields, PositionsCount.Ignored)))
			return null;
		if (oldAst.functions.length != newAst.functions.length)
			return null;
		for (i in 0...oldAst.functions.length) {
			if (!sameDigest(d -> d.functionDeclaration(oldAst.functions[i], PositionsCount.Ignored),
				d -> d.functionDeclaration(newAst.functions[i], PositionsCount.Ignored)))
				return null;
		}
		if (oldAst.classes.length == 0 || oldAst.classes.length != newAst.classes.length)
			return null;

		var changedFields:Array<FastFieldTarget> = [];
		var removedFieldInits:Array<String> = [];
		var changedMethods:Array<FastBodyTarget> = [];
		var shiftedMethods:Array<FastBodyTarget> = [];
		var removedMethods:Array<String> = [];
		var handledAgain:Map<String, Bool> = [];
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
				if (of == null) {
					anyMemberChange = true;
					if (nf.initializer != null)
						changedFields.push({className: className, fieldName: nf.name});
				} else {
					final oldField = of;
					if (!sameDigest(d -> d.fields([oldField], PositionsCount.Ignored),
						d -> d.fields([nf], PositionsCount.Ignored))) {
						anyMemberChange = true;
						onlyAddedFields = false;
						if (nf.initializer != null)
							changedFields.push({className: className, fieldName: nf.name});
					}
				}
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
				if (om == null) {
					if (isGeneric || nm.name == "new" || nm.isInline == true || nm.isExtern == true
						|| (nm.typeParameters != null && nm.typeParameters.length > 0)
						|| AstFunctions.leavesSignatureToInference(nm))
						return null;
					anyMemberChange = true;
					onlyAddedFields = false;
					changedMethods.push({
						canonicalName: qn,
						owner: className,
						isStatic: nm.isStatic,
						classDecl: newCls,
						fn: nm,
						bodyChanged: true,
						shiftDelta: 0,
						oldFile: null
					});
					handledAgain.set(qn, true);
				} else {
					final oldMethod = om;
					var sigSame = sameDigest(d -> d.functionDeclaration(oldMethod, PositionsCount.Ignored,
						FUNCTION_BODY_SKIP),
						d -> d.functionDeclaration(nm, PositionsCount.Ignored, FUNCTION_BODY_SKIP));
					var bodySame = sameDigest(d -> d.body(oldMethod.body, PositionsCount.Ignored),
						d -> d.body(nm.body, PositionsCount.Ignored));
					var needsAgain = again.exists(qn);
					if (!sigSame || !bodySame || needsAgain) {
						if (isGeneric || nm.name == "new" || nm.isInline == true || om.isInline == true
							|| nm.isExtern == true || om.isExtern == true
							|| (nm.typeParameters != null && nm.typeParameters.length > 0)
							|| (om.typeParameters != null && om.typeParameters.length > 0)
							|| AstFunctions.leavesSignatureToInference(nm)
							|| purity.pure.exists(qn) || purity.noReturn.exists(qn))
							return null;
						if (!sigSame || !bodySame) {
							anyMemberChange = true;
							onlyAddedFields = false;
						}
						changedMethods.push({
							canonicalName: qn,
							owner: className,
							isStatic: nm.isStatic,
							classDecl: newCls,
							fn: nm,
							bodyChanged: true,
							shiftDelta: 0,
							oldFile: null
						});
						handledAgain.set(qn, true);
					} else if (om.span.start != nm.span.start || om.span.end != nm.span.end) {
						var pureShift = sameSourceSlice(om.span, nm.span) ? nm.span.start - om.span.start : 0;
						if (pureShift != 0)
							shiftedMethods.push({
								canonicalName: qn,
								owner: className,
								isStatic: nm.isStatic,
								classDecl: newCls,
								fn: nm,
								bodyChanged: false,
								shiftDelta: pureShift,
								oldFile: om.span.file
							});
					}
				}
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
					handledAgain.set(qn, true);
				}
			}
		}

		for (u in again.keys())
			if (!handledAgain.exists(u))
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

	/** Resolves canonical function names in `wanted` to eligible `FastBodyTarget`s in `ast`, or null if any cannot be fast-retyped. */
	static function resolveModuleBodyTargets(moduleName:String, ast:AstProgram,
			purity:compiler.semantic.ProgramPurity, wanted:Map<String, Bool>):Null<Array<FastBodyTarget>> {
		var targets:Array<FastBodyTarget> = [];
		var found:Map<String, Bool> = [];
		inline function eligible(fn:AstFunction, ownerTypeParams:Int, ownerExtern:Bool, qn:String):Bool
			return fn.name != "new" && fn.isInline != true && fn.isExtern != true
				&& ownerTypeParams == 0 && !ownerExtern
				&& (fn.typeParameters == null || fn.typeParameters.length == 0)
				&& !AstFunctions.leavesSignatureToInference(fn)
				&& !purity.noReturn.exists(qn);

		for (fn in ast.functions) {
			var qn = ModuleCanonicalizer.canonicalName(moduleName, fn.name);
			if (!wanted.exists(qn))
				continue;
			if (!eligible(fn, 0, false, qn))
				return null;
			found.set(qn, true);
			targets.push({
				canonicalName: qn,
				owner: null,
				isStatic: true,
				classDecl: null,
				fn: fn,
				bodyChanged: true,
				shiftDelta: 0,
				oldFile: null
			});
		}
		for (cls in ast.classes) {
			var className = ModuleCanonicalizer.typePath(moduleName, ast.packageName, cls.name, cls.visibility);
			var ownerTypeParams = cls.typeParameters.length;
			var ownerExtern = cls.isExtern == true;
			for (m in cls.methods) {
				var qn = className + "." + m.name;
				if (!wanted.exists(qn))
					continue;
				if (!eligible(m, ownerTypeParams, ownerExtern, qn))
					return null;
				found.set(qn, true);
				targets.push({
					canonicalName: qn,
					owner: className,
					isStatic: m.isStatic,
					classDecl: cls,
					fn: m,
					bodyChanged: true,
					shiftDelta: 0,
					oldFile: null
				});
			}
		}
		return Maps.size(found) == Maps.size(wanted) ? targets : null;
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

	static function cleanupTypingBindings(semantic:compiler.semantic.SemanticProgram,
			typingSession:TypingSession, prevTypes:compiler.types.DeclarationTypes):Void {
		semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
		semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
		semantic.declarations.bindReads(null);
		semantic.declarations.bindTypes(prevTypes);
		if (typingSession.types != null)
			typingSession.types.endTyping();
	}

	/**
	 * The bodies of `state` that failed in the analysis before, or named what there is not (`SemanticProgram.toleratedIn`): an edit of
	 * the module types them again wherever it is. Null when a declaration of the module names what there is not, which only the full
	 * analysis finds again.
	 */
	static function bodiesTypedAgain(semantic:compiler.semantic.SemanticProgram,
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
	static function replaceTolerated(semantic:compiler.semantic.SemanticProgram, typed:Map<String, Bool>,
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

	static function dependenciesSubset(next:Array<String>, previous:Array<String>):Bool {
		if (next.length == 0)
			return true;
		var prevSet:Map<String, Bool> = [for (d in previous) d => true];
		for (d in next)
			if (!prevSet.exists(d))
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
			purity:compiler.semantic.ProgramPurity,
			again:Map<String, Bool>):Null<Array<FastBodyTarget>> {
		if (oldAst.packageName != newAst.packageName)
			return null;
		if (oldAst.imports.length != newAst.imports.length)
			return null;
		for (i in 0...oldAst.imports.length) {
			var a = oldAst.imports[i], b = newAst.imports[i];
			if (a.path != b.path || a.alias != b.alias)
				return null;
		}
		var oldUsings = oldAst.usings ?? [], newUsings = newAst.usings ?? [];
		if (oldUsings.length != newUsings.length)
			return null;
		for (i in 0...oldUsings.length)
			if (oldUsings[i].path != newUsings[i].path)
				return null;

		if (oldAst.aliases.length != newAst.aliases.length)
			return null;
		for (i in 0...oldAst.aliases.length)
			if (!sameDigest(d -> d.alias(oldAst.aliases[i], PositionsCount.Ignored),
				d -> d.alias(newAst.aliases[i], PositionsCount.Ignored)))
				return null;

		if (oldAst.interfaces.length != newAst.interfaces.length)
			return null;
		for (i in 0...oldAst.interfaces.length)
			if (!sameDigest(d -> d.interfaceDeclaration(oldAst.interfaces[i], PositionsCount.Ignored),
				d -> d.interfaceDeclaration(newAst.interfaces[i], PositionsCount.Ignored)))
				return null;

		if (oldAst.enums.length != newAst.enums.length)
			return null;
		for (i in 0...oldAst.enums.length)
			if (!sameDigest(d -> d.enumDeclaration(oldAst.enums[i], PositionsCount.Ignored),
				d -> d.enumDeclaration(newAst.enums[i], PositionsCount.Ignored)))
				return null;

		if (oldAst.abstracts.length != newAst.abstracts.length)
			return null;
		for (i in 0...oldAst.abstracts.length)
			if (!sameDigest(d -> d.abstractDeclaration(oldAst.abstracts[i], PositionsCount.Ignored),
				d -> d.abstractDeclaration(newAst.abstracts[i], PositionsCount.Ignored)))
				return null;

		var oldDims = oldAst.dimensions ?? [], newDims = newAst.dimensions ?? [];
		if (oldDims.length != newDims.length)
			return null;
		for (i in 0...oldDims.length)
			if (!sameDigest(d -> d.dimensionDeclaration(oldDims[i], PositionsCount.Ignored),
				d -> d.dimensionDeclaration(newDims[i], PositionsCount.Ignored)))
				return null;

		var oldFields = oldAst.fields ?? [], newFields = newAst.fields ?? [];
		if (oldFields.length != newFields.length)
			return null;
		if (oldFields.length > 0
			&& !sameDigest(d -> d.fields(oldFields, PositionsCount.Ignored),
			d -> d.fields(newFields, PositionsCount.Ignored)))
			return null;

		var targets:Array<FastBodyTarget> = [];
		var shiftedCount = 0, retyped = 0;

		inline function eligibleFunction(fn:AstFunction, ownerTypeParams:Int, ownerExtern:Bool,
				canonicalName:String, bodyChanged:Bool):Bool {
			if (fn.name == "new" || fn.isInline == true || fn.isExtern == true)
				return false;
			if (ownerTypeParams > 0 || ownerExtern || (fn.typeParameters != null && fn.typeParameters.length > 0))
				return false;
			if (AstFunctions.leavesSignatureToInference(fn))
				return false;
			if (bodyChanged && purity.noReturn.exists(canonicalName))
				return false;
			return true;
		}

		if (oldAst.functions.length != newAst.functions.length)
			return null;
		for (i in 0...oldAst.functions.length) {
			var oldFn = oldAst.functions[i], newFn = newAst.functions[i];
			if (!sameDigest(d -> d.functionDeclaration(oldFn, PositionsCount.Ignored, FUNCTION_BODY_SKIP),
				d -> d.functionDeclaration(newFn, PositionsCount.Ignored, FUNCTION_BODY_SKIP)))
				return null;
			var bodyChanged = !sameDigest(d -> d.body(oldFn.body, PositionsCount.Ignored),
				d -> d.body(newFn.body, PositionsCount.Ignored));
			var shifted = !bodyChanged && (oldFn.span.start != newFn.span.start || oldFn.span.end != newFn.span.end);
			var typedAgain = again.exists(ModuleCanonicalizer.canonicalName(moduleName, newFn.name));
			if (typedAgain)
				retyped++;
			if (bodyChanged || typedAgain) {
				var canonicalName = ModuleCanonicalizer.canonicalName(moduleName, newFn.name);
				if (!eligibleFunction(newFn, 0, false, canonicalName, bodyChanged))
					return null;
				targets.push({
					canonicalName: canonicalName,
					owner: null,
					isStatic: true,
					classDecl: null,
					fn: newFn,
					bodyChanged: true,
					shiftDelta: 0,
					oldFile: null
				});
			} else if (shifted && shiftedCount < MAX_FAST_SHIFTED_FUNCTIONS) {
				var canonicalName = ModuleCanonicalizer.canonicalName(moduleName, newFn.name);
				if (eligibleFunction(newFn, 0, false, canonicalName, false)) {
					shiftedCount++;
					var pureShift = sameSourceSlice(oldFn.span, newFn.span)
						? newFn.span.start - oldFn.span.start : 0;
					targets.push({
						canonicalName: canonicalName,
						owner: null,
						isStatic: true,
						classDecl: null,
						fn: newFn,
						bodyChanged: false,
						shiftDelta: pureShift,
						oldFile: pureShift != 0 ? oldFn.span.file : null
					});
				}
			}
		}

		if (oldAst.classes.length != newAst.classes.length)
			return null;
		for (ci in 0...oldAst.classes.length) {
			var oldCls = oldAst.classes[ci], newCls = newAst.classes[ci];
			if (!sameDigest(d -> d.classDeclaration(oldCls, PositionsCount.Ignored, CLASS_HEADER_SKIP),
				d -> d.classDeclaration(newCls, PositionsCount.Ignored, CLASS_HEADER_SKIP)))
				return null;
			if (oldCls.methods.length != newCls.methods.length)
				return null;
			var className = ModuleCanonicalizer.typePath(moduleName, newAst.packageName, newCls.name,
				newCls.visibility);
			var ownerTypeParams = newCls.typeParameters.length;
			var ownerExtern = newCls.isExtern == true;
			for (mi in 0...oldCls.methods.length) {
				var oldM = oldCls.methods[mi], newM = newCls.methods[mi];
				if (!sameDigest(d -> d.functionDeclaration(oldM, PositionsCount.Ignored, FUNCTION_BODY_SKIP),
					d -> d.functionDeclaration(newM, PositionsCount.Ignored, FUNCTION_BODY_SKIP)))
					return null;
				var bodyChanged = !sameDigest(d -> d.body(oldM.body, PositionsCount.Ignored),
					d -> d.body(newM.body, PositionsCount.Ignored));
				var shifted = !bodyChanged && (oldM.span.start != newM.span.start || oldM.span.end != newM.span.end);
				var typedAgain = again.exists(className + "." + newM.name);
				if (typedAgain)
					retyped++;
				if (bodyChanged || typedAgain) {
					var canonicalName = className + "." + newM.name;
					if (!eligibleFunction(newM, ownerTypeParams, ownerExtern, canonicalName, bodyChanged))
						return null;
					targets.push({
						canonicalName: canonicalName,
						owner: className,
						isStatic: newM.isStatic,
						classDecl: newCls,
						fn: newM,
						bodyChanged: true,
						shiftDelta: 0,
						oldFile: null
					});
				} else if (shifted && shiftedCount < MAX_FAST_SHIFTED_FUNCTIONS) {
					var canonicalName = className + "." + newM.name;
					if (eligibleFunction(newM, ownerTypeParams, ownerExtern, canonicalName, false)) {
						shiftedCount++;
						var pureShift = sameSourceSlice(oldM.span, newM.span)
							? newM.span.start - oldM.span.start : 0;
						targets.push({
							canonicalName: canonicalName,
							owner: className,
							isStatic: newM.isStatic,
							classDecl: newCls,
							fn: newM,
							bodyChanged: false,
							shiftDelta: pureShift,
							oldFile: pureShift != 0 ? oldM.span.file : null
						});
					}
				}
			}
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
