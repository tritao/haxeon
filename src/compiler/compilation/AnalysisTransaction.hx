package compiler.compilation;

import compiler.Compiler;
import compiler.Compiler.AnalysisResult;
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
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.ModuleScope;
import compiler.semantic.ProgramNames;
import compiler.semantic.SemanticAssembly;
import compiler.semantic.UnitKind;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstBody.AstBodyBuilder;
import compiler.syntax.AstFunctions;
import compiler.syntax.CanonicalDigest;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedDeclarations;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.TypingFailure;
import compiler.types.typing.TypingSession;
import compiler.types.typing.UnitRecords;

private typedef FastBodyTarget = {
	final canonicalName:String;
	final owner:Null<String>;
	final isStatic:Bool;
	final classDecl:Null<AstClass>;
	final fn:AstFunction;
	final bodyChanged:Bool;
}

/** Runs compiler analysis transactionally without assembling or publishing a runtime artifact. */
class AnalysisTransaction {
	static inline final MAX_FAST_SHIFTED_FUNCTIONS = 64;

	/** How many edited modules an editor's fast path types: those edited since the last analysis, which are one but for a rename. */
	static inline final MAX_FAST_MODULES = 8;

	static final CLASS_HEADER_SKIP = ["methods"];
	static final FUNCTION_BODY_SKIP = ["statements"];

	final compiler:Compiler;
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

	public function new(compiler:Compiler, entryModule:String, token:Null<CancellationToken>,
			request:Compiler.AnalysisRequest) {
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
			startedAt = Sys.time() * 1000.0;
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
			diagnosticModules.sort(Reflect.compare);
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
				integerTextUses: [],
				typedefMutations: typed.typedefMutations,
				discardedResults: typed.discardedResults,
				unclosedDisposables: typed.unclosedDisposables,
				mutexDeferReleases: typed.mutexDeferReleases
			};
			return {
				moduleNames: frontend.moduleNames,
				retyped: frontend.retyped,
				diagnosticModules: diagnosticModules,
				elapsedMs: Sys.time() * 1000.0 - startedAt,
				unboundLocals: lint.unboundLocals,
				nonExceptionThrows: lint.nonExceptionThrows,
				lambdaTrailingValues: lint.lambdaTrailingValues,
				integerTextUses: lint.integerTextUses,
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
		} catch (error:haxe.Exception) {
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
		for (dirtyState in dirtyStates) {
			result = trySingleFileBodyFastPath(snapshot, programNames, semantic, typedDeclarations, dirtyState,
				startedAt);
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
			elapsedMs: Sys.time() * 1000.0 - startedAt,
			unboundLocals: lint.unboundLocals,
			nonExceptionThrows: lint.nonExceptionThrows,
			lambdaTrailingValues: lint.lambdaTrailingValues,
			integerTextUses: lint.integerTextUses,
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
			dirtyState:ModuleState, startedAt:Float):Null<AnalysisResult> {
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
		if (targets == null)
			return null;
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

		// Canonicalize only the changed (and small number of shifted) functions.
		var retypedNames:Array<String> = [];
		var typedFunctions:Array<TypedFunction> = [];
		var typedCount = 0;
		var previousDiagnostics = dirtyState.diagnostics;
		var partial:Array<TypedFunction> = [];

		if (targets.length > 0) {
			var index = programNames.index(),
				packageName = newAst.packageName,
				scope = new ModuleScope(dirtyState.name, newAst,
					SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(newAst.imports),
					programNames.otherNameTargets),
					packageName == null ? null : index.visibleTypes(packageName), writable.leftOut, programNames,
					index);
			var bodyBuilder = new AstBodyBuilder();
			var canonicalTargets:Array<{target:FastBodyTarget, canonical:AstFunction}> = [];
			for (target in targets) {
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
			typingSession.env.compatHaxe = context.options.compatHaxe;
			typingSession.nullSafety.rules = context.options.nullSafety;
			typingSession.keepsCheckedBodies = true;
			typingSession.keepsPartialBodies = true;
			typingSession.recordsUnitLintFacts = context.session != null;
			var bodyTyper = BodyTyper.fromSession(typingSession);

			var moduleKeys:Array<compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys> = [];
			for (name in programNames.moduleOrder) {
				var keys = snapshot.declarationKeys.kept(snapshot.inputs.moduleId(name));
				if (keys != null)
					moduleKeys.push(keys);
			}
			var prevSourcePackages = new compiler.SourcePackages(context.options.sourcePackages);
			var localTolerated:Null<Array<Diagnostic>> = tolerateUnresolved ? [] : null;
			var localToleratedIn:Null<Array<Null<String>>> = tolerateUnresolved ? [] : null;
			var prevDeclTypes = semantic.declarations.types;
			semantic.declarations.bindSourcePackages(prevSourcePackages);
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(localTolerated, localToleratedIn);
			typingSession.bindSemantic(semantic, bodyTyper.defaultValueType, null, moduleKeys, false);
			typingSession.bindNominalDeclarations();
			for (name in snapshot.purity.noReturn.keys())
				typingSession.noReturnFunctions.set(name, true);
			typingSession.usePureFunctions(snapshot.purity.pure, () -> snapshot.purity.currentTables(), false);
			// Seed only unannotated signatures and unannotated fields from the warm session.
			var inferredByKey:Map<String, compiler.types.DeclarationTypes.InferredSignature> = [];
			for (modState in snapshot.modules) {
				var record = modState.sessionRecord;
				if (record != null)
					for (key => sig in record.inferredSignatures)
						inferredByKey.set(key, sig);
			}
			var declTypes = typingSession.types;
			if (declTypes != null && !Maps.isEmpty(inferredByKey))
				declTypes.seedFunctions(key -> inferredByKey.get(key), [], false);
			if (declTypes != null && !Maps.isEmpty(programNames.inferredDeclarations))
				for (cls in typedDeclarations.classes)
					for (field in cls.fields) {
						var key = cls.name + "." + field.name;
						if (programNames.inferredDeclarations.exists(key))
							declTypes.seedField(key, field.type);
					}
			if (PeakProbe.on())
				PeakProbe.mark("fast-bind-done", "keys=" + moduleKeys.length);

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
			} catch (error:haxe.Exception) {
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
				for (fn in typedFunctions)
					if (fn.releasedReaches == null)
						writable.units.setLintFacts(fn.name,
							FrontendLoweringPhase.lintFactsOf(fn, lintUnits.get(fn.name)));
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
		compiler.retireSupersededSources();

		var diagnosticModules:Array<String> = [];
		if ((previousDiagnostics.length > 0 || writable.diagnostics.length > 0)
			&& diagnosticFingerprint(previousDiagnostics) != diagnosticFingerprint(writable.diagnostics))
			diagnosticModules.push(dirtyState.name);
		if (PeakProbe.on())
			PeakProbe.mark("lsp-fast-body", dirtyState.name + " targets=" + targets.length + " typed=" + typedCount
				+ " ms=" + Math.round(Sys.time() * 1000.0 - startedAt));
		return {
			moduleNames: programNames.moduleOrder.copy(),
			retyped: retypedNames,
			diagnosticModules: diagnosticModules,
			elapsedMs: Sys.time() * 1000.0 - startedAt,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: [],
			integerTextUses: [],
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
	 * The lint facts the modules `names` of `state` keep for their units (`ModuleUnit.lintFacts`), by module and then by unit name,
	 * so the same program lists them in the same order.
	 */
	static function programLintFacts(state:SessionState, names:Array<String>):{
		unboundLocals:Array<compiler.types.TypedAst.UnboundLocal>,
		nonExceptionThrows:Array<compiler.types.TypedAst.NonExceptionThrow>,
		lambdaTrailingValues:Array<compiler.types.TypedAst.LambdaTrailingValue>,
		integerTextUses:Array<compiler.types.TypedAst.IntegerTextUse>,
		typedefMutations:Array<compiler.types.TypedAst.TypedefMutation>,
		discardedResults:Array<compiler.types.TypedAst.DiscardedResult>,
		unclosedDisposables:Array<compiler.types.TypedAst.UnclosedDisposable>,
		mutexDeferReleases:Array<compiler.types.TypedAst.MutexDeferRelease>
	} {
		var unboundLocals:Array<compiler.types.TypedAst.UnboundLocal> = [],
			nonExceptionThrows:Array<compiler.types.TypedAst.NonExceptionThrow> = [],
			lambdaTrailingValues:Array<compiler.types.TypedAst.LambdaTrailingValue> = [],
			integerTextUses:Array<compiler.types.TypedAst.IntegerTextUse> = [],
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
			units.sort(Reflect.compare);
			for (unit in units) {
				var facts = held.get(unit);
				if (facts == null)
					continue;
				for (fact in facts)
					switch fact {
						case Unbound(local): unboundLocals.push(local);
						case NonExceptionThrown(thrown): nonExceptionThrows.push(thrown);
						case TrailingValue(lambda): lambdaTrailingValues.push(lambda);
						case IntegerText(use): integerTextUses.push(use);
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
			integerTextUses: integerTextUses,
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
					bodyChanged: true
				});
			} else if (shifted && shiftedCount < MAX_FAST_SHIFTED_FUNCTIONS) {
				var canonicalName = ModuleCanonicalizer.canonicalName(moduleName, newFn.name);
				if (eligibleFunction(newFn, 0, false, canonicalName, false)) {
					shiftedCount++;
					targets.push({
						canonicalName: canonicalName,
						owner: null,
						isStatic: true,
						classDecl: null,
						fn: newFn,
						bodyChanged: false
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
						bodyChanged: true
					});
				} else if (shifted && shiftedCount < MAX_FAST_SHIFTED_FUNCTIONS) {
					var canonicalName = className + "." + newM.name;
					if (eligibleFunction(newM, ownerTypeParams, ownerExtern, canonicalName, false)) {
						shiftedCount++;
						targets.push({
							canonicalName: canonicalName,
							owner: className,
							isStatic: newM.isStatic,
							classDecl: newCls,
							fn: newM,
							bodyChanged: false
						});
					}
				}
			}
		}
		// One of an abstract, or named otherwise, is not among them.
		return retyped < Maps.size(again) ? null : targets;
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
