package compiler.compilation;

import compiler.CompilerBase;
import compiler.CompilerBase.BaseAnalysisResult;
import compiler.compilation.AnalysisTransaction.FailedDependencyState;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.IntColumn;
import compiler.core.Maps;
import compiler.core.PeakProbe;
import compiler.core.Source.SourceFile;
import compiler.core.Source.SourceSpan;
import compiler.doc.DocumentationCoverage;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.query.WideDigest;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.ModuleScope;
import compiler.semantic.ProgramNames;
import compiler.semantic.SemanticAssembly;
import compiler.semantic.SemanticModel;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstBody.AstBodyBuilder;
import compiler.syntax.AstFunctions;
import compiler.syntax.CanonicalDigest;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.syntax.TokenTable;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodyCatch;
import compiler.types.TypedBody.TypedBodyCold;
import compiler.types.TypedBody.TypedBodySwitchArm;
import compiler.types.TypedBody.TypedSemanticSpan;
import compiler.types.TypedDeclarations;
import compiler.types.typing.BodyTyper;
import compiler.types.typing.NullSafetyInitialization;
import compiler.types.typing.TypingSession;

private typedef FastBodyTarget = {
	final canonicalName:String;
	final owner:Null<String>;
	final isStatic:Bool;
	final classDecl:Null<AstClass>;
	final fn:AstFunction;
	final bodyChanged:Bool;
	final shiftDelta:Null<Int>;
}

typedef FastBodyOptions = {
	final entryModule:String;
	final token:Null<CancellationToken>;
	final requireEntry:Bool;
	final roots:Array<String>;
	final indexSemantics:Bool;
	final lowers:Bool;
	final tolerateUnresolved:Bool;
	final indexedBodyModules:Null<Map<String, Bool>>;
	final repairsSyntax:Bool;
	final readsBodies:Bool;
	final describesDeclarations:Bool;
}

/**
 * Interactive editor fast paths over an already-warm `SemanticProgram` (both clean sessions and retained
 * `tolerateUnresolved` dependency body-only failures):
 * 1. Zero dirty modules: returns immediately on a clean session, or re-throws the cached dependency diagnostics.
 * 2. Single-file (or multi-file dependency-ordered) body-only retype when non-failing modules in
 *    `programNames.moduleOrder` changed only in non-inline, explicitly-typed function/method bodies. Types only those
 *    changed bodies directly with `BodyTyper` against the existing `SemanticProgram` and span-shifts byte-identical
 *    shifted functions, leaving all unchanged modules intact. Any structural, signature, import, dependency, syntax,
 *    or failing-module change clears stale failure state and falls back cleanly to the full frontend pass.
 */
@:allow(compiler.compilation)
class FastBodyAnalysis {
	static inline final MAX_FAST_SHIFTED_FUNCTIONS = 64;
	static final CLASS_HEADER_SKIP = ["methods"];
	static final FUNCTION_BODY_SKIP = ["statements"];

	final compiler:CompilerBase;
	final entryModule:String;
	final token:Null<CancellationToken>;
	final requireEntry:Bool;
	final roots:Array<String>;
	final indexSemantics:Bool;
	final lowers:Bool;
	final tolerateUnresolved:Bool;
	final indexedBodyModules:Null<Map<String, Bool>>;
	final repairsSyntax:Bool;
	final readsBodies:Bool;
	final describesDeclarations:Bool;

	function new(compiler:CompilerBase, options:FastBodyOptions) {
		this.compiler = compiler;
		this.entryModule = options.entryModule;
		this.token = options.token;
		this.requireEntry = options.requireEntry;
		this.roots = options.roots;
		this.indexSemantics = options.indexSemantics;
		this.lowers = options.lowers;
		this.tolerateUnresolved = options.tolerateUnresolved;
		this.indexedBodyModules = options.indexedBodyModules;
		this.repairsSyntax = options.repairsSyntax;
		this.readsBodies = options.readsBodies;
		this.describesDeclarations = options.describesDeclarations;
	}

	static function tryFastAnalysis(compiler:CompilerBase, options:FastBodyOptions, snapshot:SessionState,
			startedAt:Float):Null<BaseAnalysisResult> {
		if (options.lowers || !options.indexSemantics || options.requireEntry || options.readsBodies)
			return null;
		if (compiler.options.checkReuse || compiler.options.reverseTypingOrder || compiler.options.lambdaTrailingValues)
			return null;
		return new FastBodyAnalysis(compiler, options).analyze(snapshot, startedAt);
	}

	function analyze(snapshot:SessionState, startedAt:Float):Null<BaseAnalysisResult> {
		var failed = compiler.failedDependency;
		if (failed != null && !tolerateUnresolved)
			return null;
		var semantic = snapshot.semanticProgram;
		if (semantic == null || semantic.isLazy)
			return null;
		if ((semantic.tolerated != null) != tolerateUnresolved)
			return null;
		if (semantic.tolerated != null && semantic.tolerated.length > 0)
			return null;
		var typedDeclarations = snapshot.typedDeclarations;
		if (failed == null && (typedDeclarations == null || snapshot.lastTypedProgram == null
			|| snapshot.lastProgramFacts == null))
			return null;
		if (snapshot.moduleSetChanges.length > 0 || !Maps.isEmpty(snapshot.removedModules)) {
			compiler.failedDependency = null;
			return null;
		}
		if (snapshot.declarationFacts.declarationsChangedAt > snapshot.semanticProgramAt)
			return null;
		var programNames = snapshot.programNames.kept(0);
		if (programNames == null || programNames.moduleOrder.length == 0)
			return null;

		var inProgram:Map<String, Bool> = [];
		for (name in programNames.moduleOrder)
			inProgram.set(name, true);
		if (!inProgram.exists(entryModule))
			return null;
		for (root in roots)
			if (!inProgram.exists(root))
				return null;
		for (root in compiler.rootModules)
			if (!inProgram.exists(root))
				return null;

		// Scope fast-path dirtiness checks to the transitive dependency closure of `[entryModule] + roots`
		// in dependency-first post-order (`neededOrder`). An unrelated dirty or broken dependent outside the
		// closure (e.g. `Main.hx` while editing `PlaygroundState.hx`) cannot affect this analysis and must
		// not force a full frontend rebuild that evicts the wider warmed `programNames` closure.
		var scopeOrder:Array<String>;
		if (failed != null) {
			scopeOrder = programNames.moduleOrder;
		} else {
			var needed:Map<String, Bool> = [];
			scopeOrder = [];
			function visitNeeded(name:String):Void {
				if (needed.exists(name) || !inProgram.exists(name))
					return;
				var state = snapshot.modules.get(name);
				if (state == null)
					return;
				needed.set(name, true);
				for (dep in state.dependencies)
					visitNeeded(dep);
				scopeOrder.push(name);
			}
			visitNeeded(entryModule);
			for (root in roots)
				visitNeeded(root);
			for (root in compiler.rootModules)
				visitNeeded(root);
		}

		var dirtyStates:Array<ModuleState> = [];
		var maxDirty = failed != null ? 1 : 8;
		for (name in scopeOrder) {
			var state = snapshot.modules.get(name);
			if (state == null || ModuleReachability.isPlaceholder(state)) {
				compiler.failedDependency = null;
				return null;
			}
			var isDirty = if (failed != null) {
				var expectedRev = failed.moduleRevisions.get(name);
				expectedRev == null || state.revision != expectedRev;
			} else
				state.ast == null || state.revision != state.lastGoodRevision;
			if (isDirty) {
				if (failed != null && failed.failedModules.exists(name)) {
					compiler.failedDependency = null;
					return null;
				}
				if (dirtyStates.length >= maxDirty)
					return null;
				dirtyStates.push(state);
			} else if (failed == null && state.diagnostics.length > 0)
				return null;
		}

		if (dirtyStates.length == 0) {
			if (failed != null) {
				if ((entryModule == failed.entryModule || failed.failedModules.exists(entryModule))
					&& roots.length == 0)
					throw new CompileError(failed.diagnostics[0], failed.diagnostics.slice(1));
				return null;
			}
			return tryNoOpFastPath(snapshot, programNames, scopeOrder, startedAt);
		}
		if (dirtyStates.length == 1) {
			var dirtyState = dirtyStates[0];
			if (failed != null && (dirtyState.packageCode
				|| (entryModule != failed.entryModule && entryModule != dirtyState.name)))
				return null;
			return trySingleFileBodyFastPath(snapshot, programNames, scopeOrder, semantic, typedDeclarations,
				dirtyState, startedAt, failed);
		}
		// Multi-file body-only fast path in dependency-first order (`scopeOrder` post-order):
		// commit clean non-entry dependencies first against the shared warm SemanticProgram, then analyze
		// `entryModule` last so its own syntax/typing recovery stays on the ~15 ms fast path without
		// shrinking `programNames` via a full frontend rebuild.
		var entryDirty:Null<ModuleState> = null,
			otherDirty:Array<ModuleState> = [];
		for (state in dirtyStates)
			if (state.name == entryModule)
				entryDirty = state;
			else
				otherDirty.push(state);
		var allRetyped:Array<String> = [],
			allDiagnosticModules:Array<String> = [],
			totalTypedFunctions = 0;
		for (other in otherDirty) {
			var step:Null<BaseAnalysisResult>;
			try
				step = trySingleFileBodyFastPath(snapshot, programNames, scopeOrder, semantic, typedDeclarations,
					other, startedAt, null)
			catch (cancelled:compiler.core.CancellationError)
				throw cancelled
			catch (_:CompileError)
				return null;
			if (step == null)
				return null;
			for (name in step.retyped)
				allRetyped.push(name);
			for (name in step.diagnosticModules)
				if (allDiagnosticModules.indexOf(name) < 0)
					allDiagnosticModules.push(name);
			totalTypedFunctions += step.frontendTypedFunctions ?? 0;
		}
		var finalStep = entryDirty != null
			? trySingleFileBodyFastPath(snapshot, programNames, scopeOrder, semantic, typedDeclarations, entryDirty,
			startedAt, null)
			: tryNoOpFastPath(snapshot, programNames, scopeOrder, startedAt);
		if (finalStep == null)
			return null;
		for (name in finalStep.retyped)
			allRetyped.push(name);
		for (name in finalStep.diagnosticModules)
			if (allDiagnosticModules.indexOf(name) < 0)
				allDiagnosticModules.push(name);
		allDiagnosticModules.sort(Reflect.compare);
		totalTypedFunctions += finalStep.frontendTypedFunctions ?? 0;
		return {
			moduleNames: finalStep.moduleNames,
			retyped: allRetyped,
			diagnosticModules: allDiagnosticModules,
			elapsedMs: Sys.time() * 1000.0 - startedAt,
			unboundLocals: finalStep.unboundLocals,
			nonExceptionThrows: finalStep.nonExceptionThrows,
			lambdaTrailingValues: finalStep.lambdaTrailingValues,
			integerTextUses: finalStep.integerTextUses,
			typedefMutations: finalStep.typedefMutations,
			moduleNamespaceUses: finalStep.moduleNamespaceUses,
			checkedBodies: finalStep.checkedBodies,
			frontendTypedFunctions: totalTypedFunctions,
			storedModulesRestored: finalStep.storedModulesRestored
		};
	}

	function tryNoOpFastPath(snapshot:SessionState, programNames:ProgramNames, scopeOrder:Array<String>,
			startedAt:Float):Null<BaseAnalysisResult> {
		// Ensure requested entry/roots (and any requested indexed body modules) have current semantic models and no released build-cache units.
		var checkModules = [entryModule];
		for (root in roots)
			checkModules.push(root);
		var requestedBodies = indexedBodyModules;
		if (requestedBodies != null)
			for (name in requestedBodies.keys())
				checkModules.push(name);
		for (name in checkModules) {
			var state = snapshot.modules.get(name);
			if (state == null || state.semanticModel == null || state.diagnostics.length > 0)
				return null;
			if (hasReleasedUnits(state))
				return null;
			if ((requestedBodies == null || requestedBodies.exists(name)) && state.hasUnindexedBodies())
				return null;
		}
		if (PeakProbe.on())
			PeakProbe.mark("lsp-fast-noop", entryModule);
		var lint = AnalysisTransaction.programLintFacts(snapshot, scopeOrder);
		return {
			moduleNames: scopeOrder.copy(),
			retyped: [],
			diagnosticModules: [],
			elapsedMs: Sys.time() * 1000.0 - startedAt,
			unboundLocals: lint.unboundLocals,
			nonExceptionThrows: lint.nonExceptionThrows,
			lambdaTrailingValues: lint.lambdaTrailingValues,
			integerTextUses: lint.integerTextUses,
			typedefMutations: lint.typedefMutations,
			moduleNamespaceUses: [],
			checkedBodies: [],
			frontendTypedFunctions: 0,
			storedModulesRestored: snapshot.storedModules.restoredReport()
		};
	}

	function trySingleFileBodyFastPath(snapshot:SessionState, programNames:ProgramNames, scopeOrder:Array<String>,
			semantic:SemanticProgram, typedDeclarations:Null<TypedDeclarations>,
			dirtyState:ModuleState, startedAt:Float, ?failed:FailedDependencyState):Null<BaseAnalysisResult> {
		var oldAst = failed != null ? failed.moduleAsts.get(dirtyState.name) : dirtyState.lastGoodAst,
			oldModel = failed != null ? failed.moduleModels.get(dirtyState.name) : dirtyState.lastGoodSemanticModel;
		if (oldAst == null || oldModel == null || dirtyState.packageCode
			|| snapshot.canonicalOf(dirtyState.name) == null)
			return null;
		if (hasReleasedUnits(dirtyState))
			return null;
		if (token != null)
			token.check();

		var context = new CompilationContext(compiler, snapshot, indexSemantics, requireEntry, lowers,
			tolerateUnresolved, indexedBodyModules, repairsSyntax);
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
		if (newAst == null || newModel == null)
			return null;
		if (!sameLeftOut(dirtyState.leftOut, writable.leftOut))
			return null;
		if (!dependenciesSubset(writable.dependencies, dirtyState.dependencies))
			return null;

		if (PeakProbe.on())
			PeakProbe.mark("fast-parse-done", dirtyState.name);
		var oldFile = failed != null
			? (oldModel.index.tokens.file ?? dirtyState.lastGoodTokens.file) : dirtyState.lastGoodTokens.file,
			newFile = writable.tokens.file ?? dirtyState.source;
		var targets = diffBodyOnly(dirtyState.name, oldAst, newAst, snapshot.purity, oldFile, newFile);
		if (targets == null)
			return null;
		// If the file had prior diagnostics and only whitespace/comments changed, let the normal path re-verify. So with syntax the
		// parser repaired, which no body typed here fails.
		if (targets.length == 0 && (dirtyState.diagnostics.length > 0 || writable.syntaxRepairs.length > 0))
			return null;
		// When `describesDeclarations` is active (e.g. `package.documentation = "required"`), only take the single-file body
		// fast path if every byte outside the edited function body is byte-for-byte identical (so no doc comments changed)
		// and the module already had zero missing-documentation diagnostics on its previous clean revision.
		if (describesDeclarations && failed == null) {
			var changedTarget:Null<FastBodyTarget> = null, changedCount = 0;
			for (target in targets)
				if (target.bodyChanged) {
					changedCount++;
					changedTarget = target;
				}
			if (changedCount != 1 || changedTarget == null)
				return null;
			var prevFile = dirtyState.lastGoodTokens.file;
			if (prevFile == null)
				return null;
			if (!sameBytesOutsideSpan(prevFile.bytes, dirtyState.source.bytes, changedTarget.fn.span.start,
				changedTarget.fn.span.end))
				return null;
			var prevView = dirtyState.copy();
			prevView.source = prevFile;
			if (DocumentationCoverage.ofModule(compiler, prevView).length > 0)
				return null;
		}
		if (PeakProbe.on())
			PeakProbe.mark("fast-diff-done", "targets=" + targets.length);

		// Preserve inferred field types & signatures for unchanged declarations in this module.
		for (key => type in oldModel.index.inferredFieldTypes)
			newModel.index.inferredFieldTypes.set(key, type);
		for (key => sig in oldModel.index.inferredSignatures)
			newModel.index.inferredSignatures.set(key, sig);

		// Canonicalize and re-type only changed functions; byte-identical shifted functions reuse their existing
		// TypedFunction and owned lambdas with shifted spans (zero canonicalization, zero BodyTyper, zero closure conversion).
		var retypedNames:Array<String> = [];
		var typedFunctions:Array<TypedFunction> = [];
		var typedCount = 0;
		var previousDiagnostics = dirtyState.diagnostics;

		if (targets.length > 0) {
			var retypeTargets:Array<FastBodyTarget> = [];
			var shiftedFunctions:Array<TypedFunction> = [];
			var shiftedTargetSet:Map<String, Bool> = [];
			if (oldFile != null && newFile != null) {
				var oldOrigin = oldFile.origin;
				for (target in targets) {
					var delta = target.shiftDelta;
					if (delta == null || target.bodyChanged) {
						retypeTargets.push(target);
						continue;
					}
					if (!tryShiftTargetUnits(writable, target.canonicalName, oldOrigin, newFile, delta,
						shiftedFunctions))
						retypeTargets.push(target);
					else
						shiftedTargetSet.set(target.canonicalName, true);
				}
			} else {
				retypeTargets = targets;
			}
			var index = programNames.index(),
				packageName = newAst.packageName;
			var canonicalTargets:Array<{target:FastBodyTarget, canonical:AstFunction}> = [];
			if (retypeTargets.length > 0) {
				var scope = new ModuleScope(dirtyState.name, newAst,
					SemanticAssembly.followOtherNames(context.moduleAnalyzer.importAliases(newAst.imports),
					programNames.otherNameTargets),
					packageName == null ? null : index.visibleTypes(packageName), writable.leftOut, programNames,
					index);
				var bodyBuilder = new AstBodyBuilder();
				for (target in retypeTargets) {
					var classDecl = target.classDecl;
					var canonical = ModuleCanonicalizer.canonicalFunction(target.fn, dirtyState.name, scope.locals,
						target.owner == null ? null : target.canonicalName,
						classDecl == null ? scope.aliases : scope.ofClass(classDecl), bodyBuilder);
					if (target.owner != null)
						canonical = AstFunctions.withName(canonical, target.fn.name);
					canonicalTargets.push({target: target, canonical: canonical});
				}
			}

			var recoveredErrors:Array<Diagnostic> = [],
				partial:Array<TypedFunction> = [];
			var targetSet:Map<String, Bool> = [];
			for (entry in canonicalTargets)
				targetSet.set(entry.target.canonicalName, true);

			var localTolerated:Null<Array<Diagnostic>> = tolerateUnresolved ? [] : null;
			if (canonicalTargets.length > 0) {
				var typingSession = new TypingSession(context.natives.signatures(),
					snapshot.genericSpecializations.copy(),
					context.nativeLayoutTarget());
				typingSession.recordsLambdaTrailingValues = context.options.lambdaTrailingValues;
				typingSession.env.compatHaxe = context.options.compatHaxe;
				typingSession.nullSafety.rules = context.options.nullSafety;
				typingSession.keepsCheckedBodies = true;
				typingSession.keepsPartialBodies = true;
				var bodyTyper = BodyTyper.fromSession(typingSession);

				var moduleKeys:Array<compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys>;
				var inferredByKey:Map<String, compiler.types.DeclarationTypes.InferredSignature>;
				var cachedInferredFields:Null<Array<{key:String, type:CompilerType}>> = null;
				var declChangedAt = snapshot.declarationFacts.declarationsChangedAt;
				var existingBind = failed == null ? compiler.fastBindCache : null;
				if (existingBind != null
					&& existingBind.semanticProgram == semantic
					&& existingBind.semanticProgramAt == snapshot.semanticProgramAt
					&& existingBind.declarationsChangedAt == declChangedAt
					&& existingBind.moduleCount == programNames.moduleOrder.length) {
					moduleKeys = existingBind.moduleKeys;
					inferredByKey = existingBind.inferredByKey;
					cachedInferredFields = existingBind.inferredFields;
				} else {
					moduleKeys = [];
					for (name in programNames.moduleOrder) {
						var keys = snapshot.declarationKeys.kept(snapshot.inputs.moduleId(name));
						if (keys != null)
							moduleKeys.push(keys);
					}
					inferredByKey = [];
					if (failed != null) {
						for (key => sig in failed.inferredSignatures)
							inferredByKey.set(key, sig);
					} else {
						for (modState in snapshot.modules) {
							var record = modState.sessionRecord;
							if (record != null)
								for (key => sig in record.inferredSignatures)
									inferredByKey.set(key, sig);
						}
					}
					if (!Maps.isEmpty(programNames.inferredDeclarations) && failed == null
						&& typedDeclarations != null) {
						var fields:Array<{key:String, type:CompilerType}> = [];
						for (cls in typedDeclarations.classes)
							for (field in cls.fields) {
								var key = cls.name + "." + field.name;
								if (programNames.inferredDeclarations.exists(key))
									fields.push({key: key, type: field.type});
							}
						cachedInferredFields = fields;
					}
					if (failed == null)
						compiler.fastBindCache = {
							semanticProgram: semantic,
							semanticProgramAt: snapshot.semanticProgramAt,
							declarationsChangedAt: declChangedAt,
							moduleCount: programNames.moduleOrder.length,
							moduleKeys: moduleKeys,
							inferredByKey: inferredByKey,
							inferredFields: cachedInferredFields ?? []
						};
				}
				var prevSourcePackages = new compiler.SourcePackages(context.options.sourcePackages);
				var localToleratedIn:Null<Array<Null<String>>> = tolerateUnresolved ? [] : null;
				semantic.declarations.bindSourcePackages(prevSourcePackages);
				semantic.declarations.tolerateUnresolvedReadOnly = false;
				semantic.declarations.bindTolerated(localTolerated, localToleratedIn);
				typingSession.bindSemantic(semantic, bodyTyper.defaultValueType, null, moduleKeys, false);
				typingSession.bindNominalDeclarations();
				for (name in snapshot.purity.noReturn.keys())
					typingSession.noReturnFunctions.set(name, true);
				typingSession.usePureFunctions(snapshot.purity.pure, () -> snapshot.purity.currentTables(), false);
				// Seed only unannotated signatures and unannotated fields from the warm session.
				var declTypes = typingSession.types;
				if (declTypes != null && !Maps.isEmpty(inferredByKey))
					declTypes.seedFunctions(key -> inferredByKey.get(key), [], false);
				if (declTypes != null && !Maps.isEmpty(programNames.inferredDeclarations)) {
					if (failed != null) {
						for (key => fieldType in failed.inferredFieldTypes)
							if (programNames.inferredDeclarations.exists(key))
								declTypes.seedField(key, fieldType);
					} else if (cachedInferredFields != null) {
						for (entry in cachedInferredFields)
							declTypes.seedField(entry.key, entry.type);
					}
				}
				if (PeakProbe.on())
					PeakProbe.mark("fast-bind-done", "keys=" + moduleKeys.length + " retype=" + canonicalTargets.length
						+ " shifted=" + shiftedFunctions.length);

				try {
					for (entry in canonicalTargets) {
						if (token != null)
							token.check();
						var target = entry.target;
						var unitOut = typingSession.beginUnit();
						try {
							var typedFn = bodyTyper.typeFunction(entry.canonical, target.owner, target.isStatic);
							if (typedFn.isConstructor && target.classDecl != null && target.owner != null
								&& target.bodyChanged) {
								var typedClass:Null<compiler.types.TypedAst.TypedClass> = null;
								if (typedDeclarations != null)
									for (cls in typedDeclarations.classes)
										if (cls.name == target.owner) {
											typedClass = cls;
											break;
										}
								if (typedClass == null) {
									typingSession.endUnit(unitOut);
									cleanupTypingBindings(semantic, typingSession);
									return null;
								}
								var rawClass = target.classDecl;
								var canonicalClass:AstClass = {
									name: target.owner,
									nameSpan: rawClass.nameSpan,
									visibility: rawClass.visibility,
									isStruct: rawClass.isStruct,
									isExtern: rawClass.isExtern,
									isAbstract: rawClass.isAbstract,
									isFinal: rawClass.isFinal,
									typeParameters: rawClass.typeParameters,
									typeConstraints: rawClass.typeConstraints,
									metadata: rawClass.metadata,
									base: rawClass.base,
									interfaces: rawClass.interfaces,
									fields: rawClass.fields,
									methods: rawClass.methods,
									span: rawClass.span
								};
								NullSafetyInitialization.check(typingSession, canonicalClass, typedClass.fields,
									typedFn, true);
							}
							typingSession.endUnit(unitOut);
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
						} catch (error:CompileError) {
							typingSession.endUnit(unitOut);
							for (d in error.diagnostics)
								recoveredErrors.push(d);
						}
					}
					// What the editor indexes of the bodies that failed (`TypingSession.typePartialBodies`).
					if (recoveredErrors.length > 0)
						partial = typingSession.typePartialBodies();
				} catch (error:Exception) {
					cleanupTypingBindings(semantic, typingSession);
					if (PeakProbe.on())
						PeakProbe.mark("fast-type-done", "typed=" + typedCount);
					if (error is compiler.core.CancellationError)
						throw error;
					// Unexpected typing condition (e.g. generic/dynamic edge case): fall back cleanly to full frontend.
					return null;
				}
				cleanupTypingBindings(semantic, typingSession);
			}
			if (PeakProbe.on())
				PeakProbe.mark("fast-type-done", "typed=" + typedCount + " shifted=" + shiftedFunctions.length);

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
			if (recoveredErrors.length > 0) {
				context.moduleAnalyzer.suggestImports(recoveredErrors);
				for (d in recoveredErrors)
					allDiagnostics.push(d);
				// Publish error diagnostics + recovered semantic model onto live compiler module state, matching normal catch path.
				var liveState = compiler.modules.get(dirtyState.name);
				if (liveState != null) {
					liveState.diagnostics = allDiagnostics;
					newModel.index.indexTypeReferences(snapshot.semanticWorkspace.resolveTypeSymbolId, token);
					var found = typedFunctions.concat(partial), indexed:Map<String, Bool> = [];
					for (fn in found) {
						newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
							snapshot.semanticWorkspace.resolveEnumCaseId, token);
						indexed.set(fn.name, true);
					}
					// The bodies not typed again are as the last analysis left them; a target that failed is in `partial`.
					// Under selective body indexing, defer untouched bodies so mid-edit broken-dot keystrokes stay fast.
					if (indexedBodyModules == null) {
						compiler.recoveredUnindexed = null;
						for (name => unit in writable.units.all) {
							var fn = unit.typed;
							if (fn != null && fn.releasedReaches == null && !indexed.exists(name)
								&& !FrontendTypingPhase.selectedOrigin(fn, targetSet, writable.units, 0))
								newModel.index.indexTypedFunction(fn, snapshot.semanticWorkspace.resolveSymbolId,
									snapshot.semanticWorkspace.resolveEnumCaseId, token);
						}
					} else {
						var deferred:Map<String, TypedFunction> = [];
						for (name => unit in writable.units.all) {
							var fn = unit.typed;
							if (fn != null && fn.releasedReaches == null && !indexed.exists(name)
								&& !FrontendTypingPhase.selectedOrigin(fn, targetSet, writable.units, 0))
								deferred.set(name, fn);
						}
						compiler.recoveredUnindexed = Maps.isEmpty(deferred) ? null : {
							module: dirtyState.name,
							model: newModel,
							units: deferred
						};
					}
					liveState.recoveredAst = newAst;
					liveState.recoveredTokens = writable.tokens;
					liveState.recoveredSemanticModel = newModel;
				}
				releaseAndThrow(failed != null ? recoveredErrors.concat(failed.diagnostics) : recoveredErrors);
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
			writable.diagnostics = allDiagnostics;
		}

		// Index declarations + type references + the newly typed function(s) into writable.semanticModel.
		// Because no declarations changed in any module, snapshot.semanticWorkspace's resolution cache remains 100% valid!
		// Leave untouched functions of dirtyState in writable.unindexedBodies when selective body indexing is active
		// so single-file edits on large modules (e.g. 3,500 lines) avoid re-indexing 150+ untouched methods per keystroke.
		newModel.index.indexTypeReferences(snapshot.semanticWorkspace.resolveTypeSymbolId, token);
		var indexedNow:Map<String, Bool> = [];
		var indexAllBodies = indexedBodyModules == null;
		for (fn in typedFunctions) {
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
		commitSingleFileUpdate(snapshot, dirtyState, writable, newAst, newModel, failed, targets.length, typedCount,
			startedAt);
		if (failed != null)
			throw new CompileError(failed.diagnostics[0], failed.diagnostics.slice(1));

		var diagnosticModules:Array<String> = [];
		if ((previousDiagnostics.length > 0 || writable.diagnostics.length > 0)
			&& AnalysisTransaction.diagnosticFingerprint(previousDiagnostics)
			!= AnalysisTransaction.diagnosticFingerprint(writable.diagnostics))
			diagnosticModules.push(dirtyState.name);
		return {
			moduleNames: scopeOrder.copy(),
			retyped: retypedNames,
			diagnosticModules: diagnosticModules,
			elapsedMs: Sys.time() * 1000.0 - startedAt,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: [],
			integerTextUses: [],
			typedefMutations: [],
			moduleNamespaceUses: [],
			checkedBodies: [],
			frontendTypedFunctions: typedCount,
			storedModulesRestored: snapshot.storedModules.restoredReport()
		};
	}

	/**
	 * Commits a validated single-file body-only update onto `snapshot` (clean commit or retained failed-dependency
	 * recovery snapshot) and releases unreferenced source buffers in one shared path so both cannot drift.
	 */
	function commitSingleFileUpdate(snapshot:SessionState, dirtyState:ModuleState, writable:ModuleState,
			newAst:AstProgram, newModel:SemanticModel, failed:Null<FailedDependencyState>, targetCount:Int,
			typedCount:Int, startedAt:Float):Void {
		if (failed != null) {
			writable.recoveredAst = null;
			writable.recoveredTokens = TokenTable.empty;
			writable.recoveredSemanticModel = null;
			snapshot.modules.set(dirtyState.name, writable);
			failed.moduleRevisions.set(dirtyState.name, writable.revision);
			failed.moduleAsts.set(dirtyState.name, newAst);
			failed.moduleModels.set(dirtyState.name, newModel);
		} else {
			writable.commitLastGood();
			compiler.recoveredUnindexed = null;
			snapshot.modules.set(dirtyState.name, writable);
			snapshot.semanticWorkspace.replaceModuleState(dirtyState, writable);
		}
		compiler.releaseUnusedSources();
		if (PeakProbe.on())
			PeakProbe.mark(failed != null ? "lsp-fast-recovered-body" : "lsp-fast-body",
				dirtyState.name + " targets=" + targetCount + " typed=" + typedCount
				+ " ms=" + Math.round(Sys.time() * 1000.0 - startedAt));
	}

	function releaseAndThrow(diagnostics:Array<Diagnostic>):Void {
		compiler.releaseUnusedSources();
		throw new CompileError(diagnostics[0], diagnostics.slice(1));
	}

	static function cleanupTypingBindings(semantic:SemanticProgram, typingSession:TypingSession):Void {
		semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
		semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
		semantic.declarations.bindReads(null);
		if (typingSession.types != null)
			typingSession.types.endTyping();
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

	static function hasReleasedUnits(state:ModuleState):Bool {
		for (unit in state.units.all)
			if (unit.typed != null && unit.typed.releasedReaches != null)
				return true;
		return false;
	}

	static function sameBytesOutsideSpan(oldBytes:std.bytes.Bytes, newBytes:std.bytes.Bytes, newStart:Int,
			newEnd:Int):Bool {
		var delta = newBytes.length - oldBytes.length;
		var oldEnd = newEnd - delta;
		if (newStart < 0 || newEnd < newStart || newEnd > newBytes.length || oldEnd < newStart
			|| oldEnd > oldBytes.length)
			return false;
		for (i in 0...newStart)
			if (oldBytes.get(i) != newBytes.get(i))
				return false;
		var tailLen = newBytes.length - newEnd;
		for (i in 0...tailLen)
			if (oldBytes.get(oldEnd + i) != newBytes.get(newEnd + i))
				return false;
		return true;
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

	static function sameDigest(left:CanonicalDigest->Void, right:CanonicalDigest->Void):Bool {
		var a = new WideDigest(), b = new WideDigest();
		left(new CanonicalDigest(a));
		a.finish();
		right(new CanonicalDigest(b));
		b.finish();
		return a.first == b.first && a.second == b.second && a.third == b.third && a.fourth == b.fourth;
	}

	static function sameByteRange(oldBytes:std.bytes.Bytes, oldStart:Int, oldEnd:Int, newBytes:std.bytes.Bytes,
			newStart:Int, newEnd:Int):Bool {
		var len = oldEnd - oldStart;
		if (len != newEnd - newStart)
			return false;
		if (oldStart < 0 || oldEnd > oldBytes.length || newStart < 0 || newEnd > newBytes.length)
			return false;
		for (i in 0...len)
			if (oldBytes.get(oldStart + i) != newBytes.get(newStart + i))
				return false;
		return true;
	}

	static function tryShiftTargetUnits(writable:ModuleState, canonicalName:String, oldOrigin:SourceFile,
			newSource:SourceFile, delta:Int, outShifted:Array<TypedFunction>):Bool {
		var existingUnit = writable.units.all.get(canonicalName);
		if (existingUnit == null)
			return false;
		var existingFn = existingUnit.typed;
		if (existingFn == null || existingFn.body == null || existingFn.releasedReaches != null)
			return false;
		var lambdas:Array<{name:String, unit:compiler.modules.ModuleUnits.ModuleUnit, fn:TypedFunction}> = [];
		for (name => unit in writable.units.all) {
			var fn = unit.typed;
			if (fn != null && fn.origin == canonicalName && name != canonicalName) {
				if (fn.body == null || fn.releasedReaches != null)
					return false;
				lambdas.push({name: name, unit: unit, fn: fn});
			}
		}
		var shiftedMain = shiftTypedFunction(existingFn, oldOrigin, newSource, delta);
		var shiftedLambdas:Array<{name:String, unit:compiler.modules.ModuleUnits.ModuleUnit, fn:TypedFunction}> = [];
		for (entry in lambdas)
			shiftedLambdas.push({
				name: entry.name,
				unit: entry.unit,
				fn: shiftTypedFunction(entry.fn, oldOrigin, newSource, delta)
			});
		writable.units.setTyped(canonicalName, shiftedMain, writable.revision, existingUnit.openedStructures,
			existingUnit.enumSpecializations);
		outShifted.push(shiftedMain);
		for (entry in shiftedLambdas) {
			writable.units.setTyped(entry.name, entry.fn, writable.revision, entry.unit.openedStructures,
				entry.unit.enumSpecializations);
			outShifted.push(entry.fn);
		}
		var warnings = writable.typingWarnings.get(canonicalName);
		if (warnings != null && warnings.length > 0)
			writable.typingWarnings.set(canonicalName,
				[for (w in warnings) shiftDiagnostic(w, oldOrigin, newSource, delta)]);
		return true;
	}

	static function shiftSourceFile(file:SourceFile, oldOrigin:SourceFile, newSource:SourceFile):SourceFile {
		if (file.origin != oldOrigin)
			return file;
		return file.generatedReason == null ? newSource : newSource.generatedView(file.generatedReason);
	}

	static function shiftSpan(span:SourceSpan, oldOrigin:SourceFile, newSource:SourceFile, delta:Int):SourceSpan {
		if (span.file.origin != oldOrigin)
			return span;
		return new SourceSpan(shiftSourceFile(span.file, oldOrigin, newSource), span.start + delta, span.end + delta);
	}

	static function shiftDiagnostic(diagnostic:Diagnostic, oldOrigin:SourceFile, newSource:SourceFile,
			delta:Int):Diagnostic {
		if (diagnostic.span.file.origin != oldOrigin && diagnostic.fixes.length == 0)
			return diagnostic;
		var fixes = diagnostic.fixes.length == 0 ? diagnostic.fixes : [
			for (fix in diagnostic.fixes)
				{
					id: fix.id,
					title: fix.title,
					edits: [
						for (edit in fix.edits)
							{span: shiftSpan(edit.span, oldOrigin, newSource, delta), replacement: edit.replacement}
					]
				}
		];
		var shifted = new Diagnostic(diagnostic.code, diagnostic.message,
			shiftSpan(diagnostic.span, oldOrigin, newSource, delta), diagnostic.severity, fixes,
			diagnostic.unresolvedName);
		for (note in diagnostic.notes)
			shifted.notes.push(note);
		for (candidate in diagnostic.importCandidates)
			shifted.importCandidates.push(candidate);
		return shifted;
	}

	static function shiftTypedFunction(fn:TypedFunction, oldOrigin:SourceFile, newSource:SourceFile,
			delta:Int):TypedFunction {
		var body = fn.body;
		var shiftedBody = body == null ? null : shiftTypedBody(body, oldOrigin, newSource, delta);
		var warnings = fn.warnings;
		var shiftedWarnings = warnings == null ? null
			: [for (w in warnings) shiftDiagnostic(w, oldOrigin, newSource, delta)];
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
			arguments: fn.arguments,
			result: fn.result,
			dispatchEntry: fn.dispatchEntry,
			body: shiftedBody,
			cells: fn.cells,
			cellCaptures: fn.cellCaptures,
			span: shiftSpan(fn.span, oldOrigin, newSource, delta),
			warnings: shiftedWarnings,
			releasedReaches: fn.releasedReaches
		};
	}

	static function shiftTypedBody(body:TypedBody, oldOrigin:SourceFile, newSource:SourceFile,
			delta:Int):TypedBody {
		var files = body.files,
			hasMatch = false;
		for (file in files)
			if (file.origin == oldOrigin) {
				hasMatch = true;
				break;
			}
		if (!hasMatch)
			return body;
		var shiftFile:Array<Bool> = [for (file in files) file.origin == oldOrigin];
		var newFiles:Array<SourceFile> = [for (file in files) shiftSourceFile(file, oldOrigin, newSource)];
		var cold = body.cold,
			spanFiles = cold == null ? null : cold.spanFiles;
		var ints = body.ints.copy();
		var newLongSpans:Null<IntColumn> = cold != null && cold.longSpans != null ? cold.longSpans.copy() : null;
		var longSpanShifted:Null<Array<Bool>> = newLongSpans == null ? null
			: [for (_ in 0...(newLongSpans.length >> 1)) false];
		inline function isShifted(fileIdx:Int):Bool
			return fileIdx >= 0 && fileIdx < shiftFile.length && shiftFile[fileIdx];
		inline function shiftPacked(packed:Int, fileIdx:Int):Int {
			if (!isShifted(fileIdx))
				return packed;
			if (packed >= 0) {
				var start = (packed >>> 12) + delta,
					len = packed & 0xFFF;
				if (start >= 0 && start < 0x80000)
					return (start << 12) | len;
				var longs = newLongSpans;
				if (longs == null) {
					longs = new IntColumn();
					newLongSpans = longs;
					longSpanShifted = [];
				}
				var idx = longs.length >> 1;
				longs.push2(start, start + len);
				if (longSpanShifted != null)
					longSpanShifted.push(true);
				return ~idx;
			} else {
				var idx = ~packed,
					longs = newLongSpans,
					seen = longSpanShifted;
				if (longs != null && seen != null && idx >= 0 && idx < seen.length && !seen[idx]) {
					seen[idx] = true;
					var base = idx * 2;
					longs[base] = longs[base] + delta;
					longs[base + 1] = longs[base + 1] + delta;
				}
				return packed;
			}
		}
		var exprCount = body.exprCount;
		for (id in 0...exprCount) {
			var slot = id * TypedBody.EXPR_STRIDE + 1;
			var fileIdx = spanFiles == null ? 0 : spanFiles[id];
			ints[slot] = shiftPacked(ints[slot], fileIdx);
		}
		var stmtCount = body.stmtCount(),
			stmtBase = body.stmtBase;
		for (id in 0...stmtCount) {
			var slot = stmtBase + id * TypedBody.STMT_STRIDE;
			var fileIdx = spanFiles == null ? 0 : spanFiles[exprCount + id];
			ints[slot] = shiftPacked(ints[slot], fileIdx);
		}
		var newCold:Null<TypedBodyCold> = cold;
		if (cold != null) {
			var newCatches = cold.catches == null ? null : [
				for (c in cold.catches)
					isShifted(c.spanFile)
					? new TypedBodyCatch(c.local, c.type, c.subject, c.stmtsStart, c.stmtsCount, c.spanFile,
					c.spanStart + delta, c.spanEnd + delta) : c
			];
			var newSwitchArms = cold.switchArms == null ? null : [
				for (a in cold.switchArms)
					isShifted(a.spanFile)
					? new TypedBodySwitchArm(a.valueExpr, a.subjectBinding, a.arrayPattern, a.isCatchAll,
					a.guardExpr, a.enumName, a.constructorIndex, a.bindings, a.predicates, a.spanFile,
					a.spanStart + delta, a.spanEnd + delta) : a
			];
			var newSemanticSpans = cold.semanticSpans == null ? null : [
				for (s in cold.semanticSpans)
					isShifted(s.spanFile)
					? new TypedSemanticSpan(s.kind, s.spanFile, s.spanStart + delta, s.spanEnd + delta,
					s.symbolName, s.type, s.target) : s
			];
			newCold = new TypedBodyCold(cold.extraExprIds, cold.extras, cold.spanFiles, newLongSpans, newCatches,
				cold.captures, cold.switchCases, cold.switchExprCases, newSwitchArms, cold.copyLayouts, cold.paramOps,
				newSemanticSpans);
		} else if (newLongSpans != null) {
			newCold = new TypedBodyCold(null, null, null, newLongSpans, null, null, null, null, null, null, null,
				null);
		}
		return new TypedBody(body.bytes, ints, exprCount, stmtBase, body.poolBase, body.rootStart, body.rootCount,
			body.floats, body.strings, body.locals, body.types, newFiles, newCold);
	}

	/**
	 * Verifies `newAst` differs from `oldAst` ONLY in non-inline, explicitly-typed function/method bodies,
	 * returning the list of functions to retype (changed bodies + any shifted bodies within `MAX_FAST_SHIFTED_FUNCTIONS`),
	 * or null if any declaration, import, field, constructor, signature, or unsupported construct changed.
	 */
	static function diffBodyOnly(moduleName:String, oldAst:AstProgram, newAst:AstProgram,
			purity:compiler.semantic.ProgramPurity, ?oldFile:SourceFile,
			?newFile:SourceFile):Null<Array<FastBodyTarget>> {
		var oldBytes:Null<std.bytes.Bytes> = null,
			newBytes:Null<std.bytes.Bytes> = null;
		if (oldFile != null && newFile != null
			&& oldFile.bytes.length >= oldFile.byteLength
			&& newFile.bytes.length >= newFile.byteLength) {
			oldBytes = oldFile.bytes;
			newBytes = newFile.bytes;
		}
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

		var oldFields = oldAst.fields ?? [], newFields = newAst.fields ?? [];
		if (oldFields.length != newFields.length)
			return null;
		if (oldFields.length > 0
			&& !sameDigest(d -> d.fields(oldFields, PositionsCount.Ignored),
			d -> d.fields(newFields, PositionsCount.Ignored)))
			return null;

		var targets:Array<FastBodyTarget> = [];
		var shiftedCount = 0;

		inline function eligibleFunction(fn:AstFunction, ownerTypeParams:Int, ownerExtern:Bool,
				canonicalName:String, bodyChanged:Bool):Bool {
			if (fn.isInline == true || fn.isExtern == true)
				return false;
			if (ownerTypeParams > 0 || ownerExtern || (fn.typeParameters != null && fn.typeParameters.length > 0))
				return false;
			if (AstFunctions.leavesSignatureToInference(fn))
				return false;
			if (bodyChanged && (purity.pure.exists(canonicalName) || purity.noReturn.exists(canonicalName)))
				return false;
			return true;
		}

		if (oldAst.functions.length != newAst.functions.length)
			return null;
		for (i in 0...oldAst.functions.length) {
			var oldFn = oldAst.functions[i], newFn = newAst.functions[i];
			var bytesMatch = oldBytes != null && newBytes != null
				&& sameByteRange(oldBytes, oldFn.span.start, oldFn.span.end, newBytes, newFn.span.start,
				newFn.span.end);
			if (bytesMatch && oldFn.span.start == newFn.span.start && oldFn.span.end == newFn.span.end)
				continue;
			if (!sameDigest(d -> d.functionDeclaration(oldFn, PositionsCount.Ignored, FUNCTION_BODY_SKIP),
				d -> d.functionDeclaration(newFn, PositionsCount.Ignored, FUNCTION_BODY_SKIP)))
				return null;
			if (bytesMatch) {
				var canonicalName = ModuleCanonicalizer.canonicalName(moduleName, newFn.name);
				if (eligibleFunction(newFn, 0, false, canonicalName, false)) {
					targets.push({
						canonicalName: canonicalName,
						owner: null,
						isStatic: true,
						classDecl: null,
						fn: newFn,
						bodyChanged: false,
						shiftDelta: newFn.span.start - oldFn.span.start
					});
					continue;
				}
			}
			var bodyChanged = !sameDigest(d -> d.body(oldFn.body, PositionsCount.Ignored),
				d -> d.body(newFn.body, PositionsCount.Ignored));
			var shifted = !bodyChanged && (oldFn.span.start != newFn.span.start || oldFn.span.end != newFn.span.end);
			if (bodyChanged) {
				var canonicalName = ModuleCanonicalizer.canonicalName(moduleName, newFn.name);
				if (!eligibleFunction(newFn, 0, false, canonicalName, true))
					return null;
				targets.push({
					canonicalName: canonicalName,
					owner: null,
					isStatic: true,
					classDecl: null,
					fn: newFn,
					bodyChanged: true,
					shiftDelta: null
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
						bodyChanged: false,
						shiftDelta: null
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
				var bytesMatch = oldBytes != null && newBytes != null
					&& sameByteRange(oldBytes, oldM.span.start, oldM.span.end, newBytes, newM.span.start,
					newM.span.end);
				if (bytesMatch && oldM.span.start == newM.span.start && oldM.span.end == newM.span.end)
					continue;
				if (!sameDigest(d -> d.functionDeclaration(oldM, PositionsCount.Ignored, FUNCTION_BODY_SKIP),
					d -> d.functionDeclaration(newM, PositionsCount.Ignored, FUNCTION_BODY_SKIP)))
					return null;
				if (bytesMatch) {
					var canonicalName = className + "." + newM.name;
					if (eligibleFunction(newM, ownerTypeParams, ownerExtern, canonicalName, false)) {
						targets.push({
							canonicalName: canonicalName,
							owner: className,
							isStatic: newM.isStatic,
							classDecl: newCls,
							fn: newM,
							bodyChanged: false,
							shiftDelta: newM.span.start - oldM.span.start
						});
						continue;
					}
				}
				var bodyChanged = !sameDigest(d -> d.body(oldM.body, PositionsCount.Ignored),
					d -> d.body(newM.body, PositionsCount.Ignored));
				var shifted = !bodyChanged && (oldM.span.start != newM.span.start || oldM.span.end != newM.span.end);
				if (bodyChanged) {
					var canonicalName = className + "." + newM.name;
					if (!eligibleFunction(newM, ownerTypeParams, ownerExtern, canonicalName, true))
						return null;
					targets.push({
						canonicalName: canonicalName,
						owner: className,
						isStatic: newM.isStatic,
						classDecl: newCls,
						fn: newM,
						bodyChanged: true,
						shiftDelta: null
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
							bodyChanged: false,
							shiftDelta: null
						});
					}
				}
			}
		}
		return targets;
	}
}
