package compiler.compilation;

import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.compilation.ModuleFunctionEdges.RetentionEntry;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.ir.IrSymbol;
import compiler.ir.gen.IrGenerator;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.Typer;
import compiler.types.typing.RetainedFromPrevious;
import compiler.types.typing.TypingFailure;
import compiler.types.typing.enums.EnumRuntimeType;

/** Pre-computed line starts, ends and texts of one `SourceFile`, built once per file during `carryTolerated`. */
private typedef SourceLineIndex = {
	final file:compiler.core.Source.SourceFile;
	final starts:Array<Int>;
	final ends:Array<Int>;
	final texts:Array<String>;
	final byText:Map<String, Array<Int>>;
}

private typedef RetentionHelperEntry = {
	final name:String;
	final fn:compiler.types.TypedAst.TypedFunction;
}

private typedef ModuleRetentionSummary = {
	final helpers:Array<RetentionHelperEntry>;
	final rootEntries:Array<RetentionEntry>;
	final ownerKeys:Array<String>;
	final enumKeys:Array<String>;
	final specKeys:Array<String>;
	final rootClasses:Array<String>;
	final rootEnums:Array<String>;
	final specUnitIds:Array<Int>;
	final rootSpecs:Array<Int>;
}

/**
 * Incremental cache for `FrontendTypingPhase.retainedFromPrevious`: holds per-module helper/retention summaries and
 * reference-counted root retained generated types across warm builds, refreshing only modules whose `ModuleState` changed.
 */
@:nullSafety(Strict)
class RetentionCache {
	public var declarations:compiler.types.TypedDeclarations;
	public final declarationsChangedAt:Int;
	public final moduleOrder:Array<String>;
	public final inBuild:Map<String, Bool>;
	public var specializedClasses:Array<compiler.types.TypedAst.TypedClass>;
	public final known:Map<String, Bool>;
	public final knownCount:Int;
	public final knownEnums:Map<String, Bool>;
	public final knownEnumCount:Int;
	public final enumsByHash:Map<String, String>;
	public var factsResultLimit:Int;
	public final moduleStates:Map<String, ModuleState> = [];
	public final summaries:Map<String, ModuleRetentionSummary> = [];
	public final allHelpers:Map<String, compiler.types.TypedAst.TypedFunction> = [];
	public final rootClassCounts:Map<String, Int> = [];
	public final rootEnumCounts:Map<String, Int> = [];
	public final rootSpecCounts:Map<Int, Int> = [];
	public final membersByOwner:Map<String, Map<String, Array<RetentionEntry>>> = [];
	public final membersByEnum:Map<String, Map<String, Array<RetentionEntry>>> = [];
	public final membersBySpecialization:Map<String, Map<String, Array<RetentionEntry>>> = [];
	public final helperCallsByModule:Map<String, ModuleFunctionEdges.ModuleHelperCalls> = [];

	public function new(declarations:compiler.types.TypedDeclarations, declarationsChangedAt:Int,
			moduleOrder:Array<String>, inBuild:Map<String, Bool>,
			specializedClasses:Array<compiler.types.TypedAst.TypedClass>, known:Map<String, Bool>, knownCount:Int,
			knownEnums:Map<String, Bool>, knownEnumCount:Int, enumsByHash:Map<String, String>, factsResultLimit:Int) {
		this.declarations = declarations;
		this.declarationsChangedAt = declarationsChangedAt;
		this.moduleOrder = moduleOrder;
		this.inBuild = inBuild;
		this.specializedClasses = specializedClasses;
		this.known = known;
		this.knownCount = knownCount;
		this.knownEnums = knownEnums;
		this.knownEnumCount = knownEnumCount;
		this.enumsByHash = enumsByHash;
		this.factsResultLimit = factsResultLimit;
	}
}

/**
 * Typing phase of the frontend: semantic analysis reuse and lazy/settled store restoration,
 * program typing, retained generated types from previous builds, tolerated diagnostics relocation,
 * and semantic index rebuilding / recovery indexing.
 */
@:nullSafety(Strict)
class FrontendTypingPhase {
	/**
	 * Semantic analysis (or the previous build's, with the new bodies, when no declaration changed) and typing of the selected
	 * functions. A compile error is recorded on the module it names before it propagates.
	 */
	public static function typeProgram(build:FrontendBuild):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly,
			canonicalProgram = semanticAssembly.canonicalProgram,
			selected = semanticAssembly.selected;
		if (build.indexSemantics || context.readsBodies)
			selectReleasedIndexedBodies(build, selected);
		build.allocationAfterAnalysis = build.allocationAfterSemantic;
		build.analysisDoneAt = build.frontendDoneAt;
		build.typingDoneAt = build.frontendDoneAt;
		build.allocationAfterProgramTyping = build.allocationAfterSemantic;
		build.runtimeDependencies = [];
		var toleratedFrom:Null<SemanticProgram> = null;
		try {
			checkCancelled(build.token);
			var previousSemantic = context.state.semanticProgram;
			var canReuseSemantic = previousSemantic != null
				&& !previousSemantic.isLazy
				&& (previousSemantic.tolerated != null) == context.tolerateUnresolved
				&& context.state.declarationFacts.declarationsChangedAt <= context.state.semanticProgramAt
				&& sameDeclarations(previousSemantic.program, canonicalProgram);
			var semantic:SemanticProgram, leftOut = leftOutDeclarations(context, names);
			var lazyRestart = semanticAssembly.lazyRestart == true && !canReuseSemantic && !context.tolerateUnresolved;
			// Reused declarations are the same declarations, from the same modules, so what they left out is the same too.
			if (canReuseSemantic && previousSemantic != null) {
				semantic = previousSemantic.replaceBodies(canonicalProgram, selected);
				carryTolerated(context, semantic, selected);
			} else if (lazyRestart) {
				var onMiss = semanticAssembly.materializeName;
				var onAll = semanticAssembly.materializeAll;
				var fallbackSpan = semanticAssembly.entrySpan;
				if (fallbackSpan == null)
					for (name in names) {
						var state = context.state.modules.get(name);
						if (state != null) {
							fallbackSpan = state.source.span(0, 0);
							break;
						}
					}
				var lazySemantic:Null<SemanticProgram> = null;
				var missCallback:Null<String->Void> = null;
				if (onMiss != null) {
					var miss:(SemanticProgram, String) -> Void = onMiss;
					missCallback = name -> {
						var s = lazySemantic;
						if (s != null)
							miss(s, name);
					};
				}
				var allCallback:Null<() -> Void> = null;
				if (onAll != null) {
					var all:SemanticProgram->Void = onAll;
					allCallback = () -> {
						var s = lazySemantic;
						if (s != null)
							all(s);
					};
				}
				var madeLazy = SemanticProgram.forLazy(canonicalProgram, missCallback, allCallback,
					leftOut, context.tolerateUnresolved, fallbackSpan);
				lazySemantic = madeLazy;
				semantic = madeLazy;
				for (name => group in context.state.lifetimeGroups)
					if (!semantic.lifetimeGroups.exists(name))
						semantic.lifetimeGroups.set(name, group);
			} else {
				semantic = SemanticProgram.analyze(canonicalProgram, leftOut, context.tolerateUnresolved);
				// The new index records again what the declarations name that there is not; the bodies that had a name there is
				// not are typed again with the selected ones, so what they still miss is recorded, and nothing else is kept.
				if (previousSemantic != null && context.tolerateUnresolved)
					reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
			}
			toleratedFrom = semantic;
			semantic.staticExtensions = semanticAssembly.staticExtensions;
			// What each unit typed now reads is recorded while it is typed, and published with it (`publishUnitReads`); a compile
			// that keeps no session records only the units it uses, as nothing invalidates by the rest.
			var reads = new compiler.semantic.DeclarationReads(context.state.declarationFacts,
				context.session == null && !context.options.checkReuse),
				typeUses:Map<String, compiler.types.typing.ProgramTypeUses> = [],
				nextRegistrationSummary:Null<compiler.types.typing.TypedProgramAssembler.KeptRegistrationSummary> =
					null;
			build.reads = reads;
			semantic.declarations.bindReads(reads);
			semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
			build.allocationAfterAnalysis = AllocationMeter.sample();
			build.analysisDoneAt = now();
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
			var keptTyped:Null<compiler.types.TypedDeclarations> = canReuseSemantic
				? context.state.typedDeclarations : null;
			var unkeptSources:Null<Map<String, Bool>> = null;
			var nativeOrder:Null<Array<String>> = null;
			var lazySlots:Null<compiler.types.typing.ProgramTyper.LazyDeclarationSlots> = null;
			if (keptTyped == null && !context.tolerateUnresolved
				&& semanticAssembly.restoredDeclarationsValid == true && context.state.typedDeclarations != null
				&& !(context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))) {
				var assembled = assembleRestoredKeptDeclarations(build, false, !lazyRestart);
				keptTyped = assembled.declarations;
				unkeptSources = assembled.unkeptSources;
				nativeOrder = context.state.lastBuildNativeOrder;
				if (lazyRestart)
					lazySlots = assembled.lazySlots;
			}
			var settledLazy = lazyRestart && keptTyped != null && unkeptSources != null
				&& Maps.isEmpty(unkeptSources) && Maps.isEmpty(selected);
			var typedResult:compiler.types.Typer.MeasuredTypedProgram = settledLazy && keptTyped != null ? {
				program: settledTypedProgram(build, keptTyped),
				metrics: {
					allocationPhases: [],
					declarationMs: 0.0,
					shapeConnectionMs: 0.0,
					signatureTypingMs: 0.0,
					setupMs: 0.0,
					noReturnMs: 0.0,
					metadataMs: 0.0,
					classBodiesMs: 0.0,
					functionBodiesMs: 0.0,
					generatedMs: 0.0,
					bodyTransitionMs: 0.0,
					assemblyMs: 0.0,
					finalizationMs: 0.0
				},
				runtimeDependencies: [],
				keyPathUses: [],
				openedStructures: [],
				typedUnits: [],
				anonymousUnits: [],
				lintUnits: [],
				ownerSpecializations: [],
				inferredSignatures: [],
				checkedBodies: []
			} : try Typer.type(semantic, {
				selected: selected,
				externals: context.natives.signatures(),
				entryPoint: semanticAssembly.entryPoint,
				entrySpan: semanticAssembly.entrySpan,
				requireMain: build.lowerToIr || context.requireEntry,
				specializations: context.state.genericSpecializations,
				nativeAbiTarget: context.nativeLayoutTarget(),
				keptTyped: keptTyped,
				unkeptSources: unkeptSources,
				nativeOrder: nativeOrder,
				lazySlots: lazySlots,
				facts: semanticAssembly.facts,
				retained: retainedFromPrevious(context, names, selected, semanticAssembly.invalidated,
					semanticAssembly.owners, build.lowerToIr),
				kept: keptDeclarations(context, names, semanticAssembly.owners, typeUses,
					summary -> nextRegistrationSummary = summary),
				reverseTypingOrder: context.options.reverseTypingOrder,
				nullSafety: context.options.nullSafety,
				lambdaTrailingValues: context.options.lambdaTrailingValues,
				everyMember: context.livePatching,
				defaults: selectedDefaults(build),
				// The editor indexes the bodies checked alone, and lint reads them.
				keepCheckedBodies: build.indexSemantics || context.readsBodies,
				unitLintFacts: context.session != null,
				repairedSyntax: repairedSyntax(build),
				previousSpecialization: previousSpecialization(context.session),
				invalidated: semanticAssembly.invalidated
			}) catch (error:Dynamic) {
				semantic.declarations.bindTolerated(null, null);
				semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
				semantic.declarations.bindReads(null);
				throw error;
			};
			semantic.declarations.bindTolerated(null, null);
			semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
			build.allocationAfterProgramTyping = AllocationMeter.sample();
			build.typingDoneAt = now();
			var typedNew = typedResult.program;
			if (lazyRestart && !settledLazy && context.state.lastBuildAnonymousTypes.length > 0) {
				var existingAnon:Map<String, Bool> = [for (a in typedNew.anonymousTypes) a.name => true];
				var addedAnon = false;
				for (a in context.state.lastBuildAnonymousTypes)
					if (!existingAnon.exists(a.name)) {
						typedNew.anonymousTypes.push(a);
						existingAnon.set(a.name, true);
						addedAnon = true;
					}
				if (addedAnon)
					typedNew.anonymousTypes.sort((left, right) -> Reflect.compare(left.name, right.name));
			}
			build.typedNew = typedNew;
			context.state.lastBuildAnonymousTypes = typedNew.anonymousTypes;
			var allOpenedStructures = collectAllOpenedStructures(context, names, typedNew,
				typedResult.typedUnits, semanticAssembly.invalidated, settledLazy);
			if (context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))
				verifyRestoredDeclarations(build, typedNew, allOpenedStructures);
			build.nativeTypeDescriptors = typedNew.nativeTypeDescriptors;
			context.frontendTypedFunctions = typedNew.functions.length;
			if (Sys.getEnv("HAXEON_DUMP_OPEN_STRUCTURES") != null) {
				var count = 0;
				for (u => shapes in typedResult.openedStructures) {
					var list = [for (s in shapes.keys()) if (!StringTools.startsWith(s, "$tinst:")) s];
					if (list.length > 0) {
						count += list.length;
						Sys.stderr().writeString('open-structure: $u -> ${list.join(", ")}\n');
					}
				}
				var total = 0;
				for (_ in allOpenedStructures.keys())
					total++;
				Sys.stderr().writeString('open-structure-total: $total shapes ($count unit-openings)\n');
			}
			var previousDeclarations = context.state.typedDeclarations,
				previousFacts = context.state.lastProgramFacts,
				programFacts:compiler.ir.pipeline.ProgramFacts;
			if (previousDeclarations != null && previousFacts != null
				&& previousFacts.holdsFor(previousDeclarations, typedNew, context.livePatching, allOpenedStructures)) {
				if (context.options.checkReuse) {
					var fresh = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching,
						allOpenedStructures),
						diff = previousFacts.difference(fresh);
					if (diff != null)
						throw new InternalError('--check-reuse: reused ProgramFacts differs in $diff');
				}
				programFacts = previousFacts;
			} else
				programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching,
					allOpenedStructures);
			// Each shape's openness (ADR 0040) and each type's owner is a fact of its own: a change changes what read that fact alone.
			// A unit this build does not type keeps its IR, so one whose IR read a changed fact is typed again before IR
			// generation (a generic class's method body can move a type it holds to another owner), and any restored
			// class with stripped static initializers whose boot IR became stale is evicted from `keptTyped`.
			var lowering = context.state.loweringFacts, keepsSession = context.session != null;
			if (keepsSession)
				lowering.publish(context.state.queries, programFacts);
			build.loweringFactsChanged = keepsSession && lowering.changedAt > context.state.loweringChangesSeen;
			context.state.loweringChangesSeen = lowering.changedAt;
			var needFlippedRetype = false;
			if (build.loweringFactsChanged) {
				if (selectReleasedStaleUnits(build, typedNew))
					needFlippedRetype = true;
				if (build.lowerToIr && keptTyped != null && hasStrippedStaticInitializers(keptTyped.classes)) {
					if (lazyRestart) {
						var materializeProgram = semanticAssembly.materializeProgram;
						if (materializeProgram != null)
							canonicalProgram = materializeProgram();
						lazyRestart = false;
					}
					var rebuilt = assembleRestoredKeptDeclarations(build, true, true);
					keptTyped = rebuilt.declarations;
					unkeptSources = rebuilt.unkeptSources;
					lazySlots = null;
					needFlippedRetype = true;
				}
			}
			if (needFlippedRetype) {
				if (lazyRestart) {
					var materializeProgram = semanticAssembly.materializeProgram;
					if (materializeProgram != null)
						canonicalProgram = materializeProgram();
					lazyRestart = false;
					lazySlots = null;
				}
				if (canReuseSemantic && previousSemantic != null) {
					semantic = previousSemantic.replaceBodies(canonicalProgram, selected);
					carryTolerated(context, semantic, selected);
				} else {
					semantic = SemanticProgram.analyze(canonicalProgram, leftOut, context.tolerateUnresolved);
					if (previousSemantic != null && context.tolerateUnresolved)
						reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
				}
				toleratedFrom = semantic;
				semantic.staticExtensions = semanticAssembly.staticExtensions;
				reads = new compiler.semantic.DeclarationReads(context.state.declarationFacts,
					context.session == null && !context.options.checkReuse);
				typeUses = [];
				nextRegistrationSummary = null;
				build.reads = reads;
				semantic.declarations.bindReads(reads);
				semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
				semantic.declarations.tolerateUnresolvedReadOnly = false;
				semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
				typedResult = try Typer.type(semantic, {
					selected: selected,
					externals: context.natives.signatures(),
					entryPoint: semanticAssembly.entryPoint,
					entrySpan: semanticAssembly.entrySpan,
					requireMain: build.lowerToIr || context.requireEntry,
					specializations: context.state.genericSpecializations,
					nativeAbiTarget: context.nativeLayoutTarget(),
					keptTyped: keptTyped,
					unkeptSources: unkeptSources,
					nativeOrder: nativeOrder,
					lazySlots: lazySlots,
					facts: semanticAssembly.facts,
					retained: retainedFromPrevious(context, names, selected, semanticAssembly.invalidated,
						semanticAssembly.owners, build.lowerToIr),
					kept: keptDeclarations(context, names, semanticAssembly.owners, typeUses,
						summary -> nextRegistrationSummary = summary),
					reverseTypingOrder: context.options.reverseTypingOrder,
					nullSafety: context.options.nullSafety,
					lambdaTrailingValues: context.options.lambdaTrailingValues,
					everyMember: context.livePatching,
					defaults: selectedDefaults(build),
					keepCheckedBodies: build.indexSemantics || context.readsBodies,
					unitLintFacts: context.session != null,
					repairedSyntax: repairedSyntax(build)
				}) catch (error:Dynamic) {
					semantic.declarations.bindTolerated(null, null);
					semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
					semantic.declarations.bindReads(null);
					throw error;
				};
				semantic.declarations.bindTolerated(null, null);
				semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
				typedNew = typedResult.program;
				build.typedNew = typedNew;
				context.state.lastBuildAnonymousTypes = typedNew.anonymousTypes;
				build.nativeTypeDescriptors = typedNew.nativeTypeDescriptors;
				context.frontendTypedFunctions = typedNew.functions.length;
				allOpenedStructures = collectAllOpenedStructures(context, names, typedNew,
					typedResult.typedUnits, semanticAssembly.invalidated);
				programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching,
					allOpenedStructures);
				lowering.publish(context.state.queries, programFacts);
				context.state.loweringChangesSeen = lowering.changedAt;
			}
			build.generator = new IrGenerator(programFacts);
			if (keepsSession)
				build.generator.recordReads();
			build.typerMetrics = typedResult.metrics;
			var runtimeDependencies = typedResult.runtimeDependencies;
			build.runtimeDependencies = runtimeDependencies;
			build.keyPathUses = typedResult.keyPathUses;
			build.openedStructures = typedResult.openedStructures;
			build.typedUnits = typedResult.typedUnits;
			build.anonymousUnits = typedResult.anonymousUnits;
			build.lintUnits = typedResult.lintUnits;
			var session = context.session;
			if (!settledLazy && session != null) {
				if (nextRegistrationSummary != null) {
					session.registrationSummary = nextRegistrationSummary;
					session.programTypeUses = typeUses;
				} else if (!canReuseSemantic || session.registrationSummary == null) {
					session.registrationSummary = null;
					session.programTypeUses = typeUses;
				} else if (!Maps.isEmpty(typeUses)) {
					var last = session.programTypeUses,
						merged:Map<String, compiler.types.typing.ProgramTypeUses> = last == null ? [] : last.copy();
					for (k => v in typeUses)
						merged.set(k, v);
					session.programTypeUses = merged;
				}
			}
			if (session != null)
				for (specialization in typedResult.ownerSpecializations)
					session.ownerSpecializations.put(context.state.queries,
						IrSymbol.of(specialization.typed.name).id, specialization);
			build.inferredSignatures = typedResult.inferredSignatures;
			build.checkedBodies = typedResult.checkedBodies;
			checkTypedRuntimeDependencies(context, runtimeDependencies, names);
			context.state.semanticProgram = semantic;
			context.state.semanticProgramAt = context.state.declarationFacts.revision;
			semantic.declarations.bindReads(null);
			reportTolerated(build, toleratedFrom, names);
		} catch (error:CompileError) {
			reportTolerated(build, toleratedFrom, names);
			context.moduleAnalyzer.suggestImports(error.diagnostics);
			// Typing recovers from a failed body and goes on, so the error can carry one diagnostic per failed body: each goes to
			// the module of its file.
			for (diagnostic in error.diagnostics)
				for (name in names) {
					var state = context.state.modules.get(name);
					// A repaired module's syntax errors are its own already (`ModuleState.syntaxRepairs`).
					if (state != null && state.source.path == diagnostic.span.file.path
						&& state.diagnostics.indexOf(diagnostic) < 0)
						context.state.writableState(name, build.rollbackModules).diagnostics.push(diagnostic);
				}
			if (build.indexSemantics && (error is TypingFailure)) {
				var failure:TypingFailure = cast error;
				indexRecoveredTyping(build, failure);
				for (module in build.reindexedModules.keys())
					failure.indexedModules.set(module, true);
			}
			throw error;
		}
	}

	/** The syntax errors of the modules this build types as the parser repaired them (`ModuleState.syntaxRepairs`). */
	static function repairedSyntax(build:FrontendBuild):Array<compiler.core.Diagnostic> {
		var result:Array<compiler.core.Diagnostic> = [];
		for (name in build.names) {
			var state = build.context.state.modules.get(name);
			if (state != null)
				for (diagnostic in state.syntaxRepairs)
					result.push(diagnostic);
		}
		return result;
	}

	static function verifyRestoredDeclarations(build:FrontendBuild, typedNew:TypedProgram,
			openedStructures:Map<String, Bool>):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly;
		var freshDeclarations = compiler.types.TypedDeclarations.of(typedNew);
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var restored = state.typedDeclarations;
			if (restored == null)
				continue;
			var fresh = compiler.types.TypedDeclarations.ModuleTypedDeclarations.forModule(name, state.outline,
				freshDeclarations);
			if (fresh == null || !compiler.modules.StoredModules.sameModuleDeclarations(restored, fresh))
				throw new InternalError('--check-reuse: restored ModuleTypedDeclarations for $name differs from fresh typing');
		}
		// The program a settled restart builds in place of typing (`settledTypedProgram`): only a restart whose restored
		// declarations hold, and that restored every module's, settles. In any other build the session-wide record is the whole
		// last program, not the generated declarations a store restores, and the modules hold no restored headers to add.
		if (semanticAssembly.restoredDeclarationsValid != true || context.state.typedDeclarations == null)
			return;
		var assembled = assembleRestoredKeptDeclarations(build);
		if (!Maps.isEmpty(assembled.unkeptSources))
			return;
		var settledTyped = settledTypedProgram(build, assembled.declarations);
		function checkSet(label:String, expected:Array<String>, actual:Array<String>):Void {
			if (expected.length != actual.length) {
				var inActual:Map<String, Bool> = [for (n in actual) n => true],
					inExpected:Map<String, Bool> = [for (n in expected) n => true];
				var missing = [for (n in expected) if (!inActual.exists(n)) n],
					extra = [for (n in actual) if (!inExpected.exists(n)) n];
				throw new InternalError('--check-reuse: settled $label count ${actual.length} != ${expected.length} (missing: ${missing.slice(0, 5)}, extra: ${extra.slice(0, 5)})');
			}
			for (i in 0...expected.length)
				if (expected[i] != actual[i])
					throw new InternalError('--check-reuse: settled $label[$i] "${actual[i]}" != "${expected[i]}"');
		}
		checkSet("classes", [for (c in typedNew.classes) c.name],
			[for (c in settledTyped.classes) c.name]);
		checkSet("enums", [for (e in typedNew.enums) e.name], [for (e in settledTyped.enums) e.name]);
		checkSet("interfaces", [for (i in typedNew.interfaces) i.name],
			[for (i in settledTyped.interfaces) i.name]);
		checkSet("natives", [for (n in typedNew.natives) n.name],
			[for (n in settledTyped.natives) n.name]);
		var expectedAnon:Map<String, Bool> = [for (a in typedNew.anonymousTypes) a.name => true];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.structures() != null)
				for (entry in ModuleStructures.listed(state, semanticAssembly.owners))
					expectedAnon.set(entry.name, true);
		}
		var expectedAnonNames = [for (k in expectedAnon.keys()) k];
		expectedAnonNames.sort(Reflect.compare);
		checkSet("anonymousTypes", expectedAnonNames, [for (a in settledTyped.anonymousTypes) a.name]);
		// A settled restart types no unit: its openings are those the restored units recorded (ADR 0040), resolved as typing's are.
		var settledOpened = collectAllOpenedStructures(context, names, settledTyped, [], [], true),
			settledFacts = compiler.ir.pipeline.ProgramFacts.of(settledTyped, context.livePatching, settledOpened),
			freshFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching, openedStructures),
			factsDiff = settledFacts.difference(freshFacts);
		if (factsDiff != null)
			throw new InternalError('--check-reuse: settled ProgramFacts differs in $factsDiff');
	}

	static function appendModuleDeclarations(decls:compiler.types.TypedDeclarations.ModuleTypedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass>, enums:Array<compiler.types.TypedAst.TypedEnum>,
			interfaces:Array<compiler.types.TypedAst.TypedInterface>,
			natives:Array<compiler.types.TypedAst.TypedNative>):Void {
		for (entry in decls.classes)
			classes.push(entry);
		for (entry in decls.enums)
			enums.push(entry);
		for (entry in decls.interfaces)
			interfaces.push(entry);
		for (entry in decls.natives)
			natives.push(entry);
	}

	/** Reorders restored native declarations to match the previous build's emission order, preserving any new natives at the end. */
	static function orderNatives(natives:Array<compiler.types.TypedAst.TypedNative>,
			lastBuildNativeOrder:Array<String>):Array<compiler.types.TypedAst.TypedNative> {
		if (lastBuildNativeOrder.length == 0 || natives.length == 0)
			return natives;
		var byName:Map<String, compiler.types.TypedAst.TypedNative> = [for (n in natives) n.name => n];
		var ordered:Array<compiler.types.TypedAst.TypedNative> = [];
		for (nName in lastBuildNativeOrder) {
			var found = byName.get(nName);
			if (found != null) {
				ordered.push(found);
				byName.remove(nName);
			}
		}
		for (n in natives)
			if (byName.exists(n.name))
				ordered.push(n);
		return ordered;
	}

	public static function hasStrippedStaticInitializers(classes:Array<compiler.types.TypedAst.TypedClass>):Bool {
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline && TypedAstTools.hasStrippedInitializer(field))
					return true;
		return false;
	}

	public static function hasAnyStaticInitializer(classes:Array<compiler.types.TypedAst.TypedClass>):Bool {
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline
					&& TypedAstTools.hasInitializer(field))
					return true;
		return false;
	}

	public static function countDynamicMethods(classes:Array<compiler.types.TypedAst.TypedClass>):Int {
		var count = 0;
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline && field.isDynamicMethod == true
					&& TypedAstTools.hasInitializer(field))
					count++;
		return count;
	}

	public static function hasMissingDynamicMethodCount(state:SessionState, count:Int):Bool {
		var generation = state.irGeneration;
		for (idx in 0...count)
			if (generation.kept(IrSymbol.of("__init$method" + idx).id) == null)
				return true;
		return false;
	}

	public static function hasMissingBootIr(state:SessionState,
			classes:Array<compiler.types.TypedAst.TypedClass>):Bool {
		var generation = state.irGeneration;
		var checkedPart = false, methodIndex = 0;
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline && TypedAstTools.hasStrippedInitializer(field)) {
					if (field.isDynamicMethod == true) {
						if (generation.kept(IrSymbol.of("__init$method" + methodIndex).id) == null)
							return true;
						methodIndex++;
					} else {
						if (!checkedPart) {
							checkedPart = true;
							if (generation.kept(IrSymbol.of("__init$part0").id) == null)
								return true;
						}
						if (generation.kept(IrSymbol.of("__init$probe:" + cls.name + "." + field.name).id) == null)
							return true;
					}
				}
		return false;
	}

	static function hasUnkeptStaticInitializer(program:AstProgram, unkeptSources:Map<String, Bool>,
			sessionState:SessionState, names:Array<String>):Bool {
		for (cls in program.classes)
			if (unkeptSources.exists(cls.span.file.origin.path)) {
				for (field in cls.fields)
					if (field.isStatic && !field.isInline && field.initializer != null)
						return true;
				for (method in cls.methods)
					if (method.isStatic && method.isDynamic == true)
						return true;
			}
		// Also detect static initializers / `static dynamic` methods removed from an unkept module since the last build.
		for (name in names) {
			var state = sessionState.modules.get(name);
			if (state != null && unkeptSources.exists(state.source.path) && state.typedDeclarations != null
				&& hasAnyStaticInitializer(state.typedDeclarations.classes))
				return true;
		}
		return false;
	}

	static function assembleRestoredKeptDeclarations(build:FrontendBuild, skipStoredStaticInits:Bool = false,
			allowStaticEviction:Bool = true):{
				declarations:compiler.types.TypedDeclarations,
				unkeptSources:Map<String, Bool>,
				lazySlots:compiler.types.typing.ProgramTyper.LazyDeclarationSlots
			} {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass> = [],
			enums:Array<compiler.types.TypedAst.TypedEnum> = [],
			interfaces:Array<compiler.types.TypedAst.TypedInterface> = [],
			natives:Array<compiler.types.TypedAst.TypedNative> = [],
			unkeptSources:Map<String, Bool> = [],
			classBefore:Map<String, Int> = [],
			enumBefore:Map<String, Int> = [],
			interfaceBefore:Map<String, Int> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var decls = state.lastGoodRevision == state.revision ? state.typedDeclarations : null;
			if (decls != null && build.lowerToIr && allowStaticEviction) {
				if (skipStoredStaticInits && hasStrippedStaticInitializers(decls.classes))
					decls = null;
				else if (hasMissingBootIr(context.state, decls.classes))
					decls = null;
			}
			if (decls == null) {
				unkeptSources.set(state.source.path, true);
				classBefore.set(state.source.path, classes.length);
				enumBefore.set(state.source.path, enums.length);
				interfaceBefore.set(state.source.path, interfaces.length);
				continue;
			}
			appendModuleDeclarations(decls, classes, enums, interfaces, natives);
		}
		// If an unkept (edited) module declares or removed a non-inline static initializer or `static dynamic` method,
		// its fields can share or shift `__init$partN` / `__init$methodK` chunks with restored classes; evict stripped
		// static initializers so `bootFunction` can regenerate any affected chunk from real ASTs.
		if (build.lowerToIr && allowStaticEviction && !skipStoredStaticInits
			&& hasStrippedStaticInitializers(classes)
			&& (hasMissingDynamicMethodCount(context.state, countDynamicMethods(classes))
			|| (!Maps.isEmpty(unkeptSources)
			&& hasUnkeptStaticInitializer(build.semanticAssembly.canonicalProgram, unkeptSources, context.state,
			names)))) {
			return assembleRestoredKeptDeclarations(build, true, true);
		}
		natives = orderNatives(natives, context.state.lastBuildNativeOrder);
		return {
			declarations: new compiler.types.TypedDeclarations(classes, enums, interfaces, natives,
				stored == null ? [] : stored.genericOwnerAliases),
			unkeptSources: unkeptSources,
			lazySlots: {
				classBefore: classBefore,
				enumBefore: enumBefore,
				interfaceBefore: interfaceBefore
			}
		};
	}

	static function settledTypedProgram(build:FrontendBuild, kept:compiler.types.TypedDeclarations):TypedProgram {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations;
		if (stored == null)
			throw new InternalError("settled restart requires restored TypedDeclarations");
		var classes = kept.classes.concat(stored.classes),
			enums = kept.enums.concat(stored.enums);
		var anonymousByName:Map<String, compiler.types.TypedAst.TypedAnonymous> = [];
		for (entry in context.state.lastBuildAnonymousTypes)
			anonymousByName.set(entry.name, entry);
		var owners = build.semanticAssembly.owners;
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.structures() != null)
				for (entry in ModuleStructures.listed(state, owners))
					if (!anonymousByName.exists(entry.name))
						anonymousByName.set(entry.name, entry);
		}
		var anonymousNames = [for (key in anonymousByName.keys()) key];
		anonymousNames.sort(Reflect.compare);
		var anonymousTypes:Array<compiler.types.TypedAst.TypedAnonymous> = [];
		for (key in anonymousNames) {
			var entry = anonymousByName.get(key);
			if (entry != null)
				anonymousTypes.push(entry);
		}
		return {
			nativeAbiTarget: context.nativeLayoutTarget(),
			genericOwnerAliases: stored.genericOwnerAliases,
			nativeTypeDescriptors: [],
			enums: enums,
			interfaces: kept.interfaces,
			classes: classes,
			functions: [],
			closurePlan: {storage: [], environments: []},
			anonymousTypes: anonymousTypes,
			natives: kept.natives,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: []
		};
	}

	/**
	 * Collects all opened structure shapes from this build's typing and unchanged units in the session, resolving any generic
	 * type-parameter openings (`$tparam:owner:param` + `$tinst:owner:param:shape`) into concrete shape names (ADR 0040).
	 */
	static function collectAllOpenedStructures(context:CompilationContext, names:Array<String>,
			typedNew:compiler.types.TypedAst.TypedProgram, typedUnits:Map<String, Bool>,
			invalidated:Map<String, Bool>, settled:Bool = false):Map<String, Bool> {
		var result:Map<String, Bool> = [];
		if (context.livePatching)
			return result;
		var raw:Map<String, Bool> = [],
			typedOpened = typedNew.openStructures;
		if (typedOpened != null)
			for (entry in typedOpened.keys())
				raw.set(entry, true);
		var skip:Map<String, Bool> = [];
		for (unit in typedUnits.keys())
			skip.set(unit, true);
		for (unit in invalidated.keys())
			skip.set(unit, true);
		var typedByName:Map<String, compiler.types.TypedAst.TypedFunction> = [
			for (fn in typedNew.functions)
				fn.name => fn
		];
		for (name in names) {
			var modState = context.state.modules.get(name);
			if (modState != null && modState.units.anyOpenedStructures())
				modState.units.collectOpenedStructures(typedUnits, skip, typedByName, raw, settled);
		}
		var openedParams:Null<Map<String, Bool>> = null,
			paramPrefix = compiler.types.typing.ConversionResolver.TYPE_PARAM_PREFIX,
			instPrefix = compiler.types.typing.ConversionResolver.TYPE_INST_PREFIX;
		for (entry in raw.keys()) {
			if (StringTools.startsWith(entry, paramPrefix)) {
				if (openedParams == null)
					openedParams = [];
				openedParams.set(entry.substr(paramPrefix.length), true);
			} else if (!StringTools.startsWith(entry, instPrefix))
				result.set(entry, true);
		}
		if (openedParams != null) {
			for (entry in raw.keys()) {
				if (!StringTools.startsWith(entry, instPrefix))
					continue;
				var rest = entry.substr(instPrefix.length),
					sep = rest.indexOf("\u0001");
				if (sep <= 0)
					continue;
				var key = rest.substr(0, sep),
					shape = rest.substr(sep + 1);
				if (openedParams.exists(key))
					result.set(shape, true);
			}
		}
		return result;
	}

	/**
	 * Selects every unit of `program` kept from an earlier build whose IR read a lowering fact that changed since
	 * (`LoweringFacts.staleIr`), so it is typed and lowered again: its body may be released, and the IR of a unit typing does
	 * not visit is the one it kept. A generated function is typed with what it is made for; a shared helper is no function's (its
	 * origin is its subject), so it is invalidated and the functions of `program` using it, directly or through other shared
	 * helpers, are typed again and ask for it again. A stale unit `program` no longer has is invalidated and not typed: what typing
	 * it met and asked for (its structures, the helpers it calls) is no part of the program, and the prune drops it. Returns
	 * whether any unit was selected.
	 */
	static function selectReleasedStaleUnits(build:FrontendBuild, program:TypedProgram):Bool {
		var context = build.context,
			names = build.names,
			assembly = build.semanticAssembly,
			selected = assembly.selected,
			invalidated = assembly.invalidated,
			added = false,
			queries = context.state.queries,
			generation = context.state.irGeneration,
			lowering = context.state.loweringFacts,
			staleHelpers:Map<String, Bool> = [],
			reached:Null<Map<String, Bool>> = null;
		function sourceUnit(fn:TypedFunction):String
			return fn.origin == null ? fn.name : LambdaName.outermost(fn.origin);
		function inProgram(holder:ModuleState, unitName:String, fn:TypedFunction):Bool {
			var map = reached;
			if (map == null) {
				map = [for (current in program.functions) current.name => true];
				reached = map;
			}
			if (map.exists(unitName))
				return true;
			// Incremental typing omits unchanged declarations. Their cached bodies still participate
			// unless the declaration went away or the demand walk dropped a package body.
			if (ModuleFunctionEdges.shared(fn)
				|| fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization)
				return false;
			// A closure is regenerated with its outermost declaration. If that declaration
			// was just typed, an absent closure was removed by the edit.
			var source = sourceUnit(fn);
			if (map.exists(source) || assembly.owners.get(source) != holder.name)
				return false;
			var wholeReach = assembly.wholeReach;
			if (!holder.packageCode || wholeReach == null)
				return true;
			return wholeReach.exists(source);
		}
		function select(unitName:String, fn:TypedFunction):Void {
			if (ModuleFunctionEdges.shared(fn)) {
				staleHelpers.set(unitName, true);
				invalidated.set(unitName, true);
			} else {
				var target = sourceUnit(fn);
				selected.set(target, true);
				invalidated.set(target, true);
			}
			added = true;
		}
		for (name in names) {
			var modState = context.state.modules.get(name);
			if (modState == null)
				continue;
			for (unitName => unit in modState.units.all) {
				var fn = unit.typed, ir = unit.ir;
				if (fn == null || ir == null || unit.irPending || selected.exists(unitName))
					continue;
				if (!lowering.staleIr(queries, generation, ir.symbol.id, ir))
					continue;
				if (inProgram(modState, unitName, fn))
					select(unitName, fn);
				else
					invalidated.set(unitName, true);
			}
		}
		var facts = context.state.declarationFacts,
			irFacts = context.session == null ? null : context.session.unitIrFacts,
			users:Map<String, Bool> = [],
			growing = !Maps.isEmpty(staleHelpers);
		while (growing) {
			growing = false;
			for (name in names) {
				var modState = context.state.modules.get(name);
				if (modState != null)
					for (unitName => unit in modState.units.all) {
						var fn = unit.typed;
						if (fn == null || users.exists(unitName) || staleHelpers.exists(unitName)
							|| !inProgram(modState, unitName, fn))
							continue;
						var edge = ModuleFunctionEdges.helperEdge(modState, unitName, facts, irFacts),
							uses = edge == null ? null : edge.uses;
						if (uses != null && Lambda.exists(uses, helper -> staleHelpers.exists(helper))) {
							users.set(unitName, true);
							select(unitName, fn);
							growing = growing || staleHelpers.exists(unitName);
						}
					}
			}
		}
		return added;
	}

	/**
	 * Gives each module of `names` the unknown types its declarations named that an editor's analysis typed as `Dynamic`
	 * (`DeclarationIndex.tolerated`), once: the analysis goes on, and they are its diagnostics.
	 */
	static function reportTolerated(build:FrontendBuild, semantic:Null<SemanticProgram>, names:Array<String>):Void {
		var tolerated = semantic == null ? null : semantic.tolerated;
		if (tolerated == null || tolerated.length == 0)
			return;
		var context = build.context;
		var reported:Array<compiler.core.Diagnostic> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			for (diagnostic in tolerated)
				if (diagnostic.span.file.origin == state.source) {
					var writable = context.state.writableState(name, build.rollbackModules), known = false;
					for (existing in writable.diagnostics)
						if (existing.message == diagnostic.message && existing.span.start == diagnostic.span.start)
							known = true;
					if (!known) {
						writable.diagnostics.push(diagnostic);
						reported.push(diagnostic);
					}
				}
		}
		if (reported.length > 0)
			context.moduleAnalyzer.suggestImports(reported);
	}

	/**
		Before an analysis types the `selected` bodies again over the kept declarations: what an earlier typing tolerated in one
		of them goes (typing it again records what is still unknown there), and the rest are moved to their module's current text,
		found as the body is (by its line's text, nearest where it was), so no older text is kept.
	**/
	static function carryTolerated(context:CompilationContext, semantic:SemanticProgram,
			selected:Map<String, Bool>):Void {
		var tolerated = semantic.tolerated, functions = semantic.toleratedIn;
		if (tolerated == null || functions == null || tolerated.length == 0)
			return;
		var byPath:Map<String, compiler.core.Source.SourceFile> = [];
		for (state in context.state.modules)
			byPath.set(state.source.path, state.source);
		var selectedOwners:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var dot = name.indexOf(".");
			while (dot >= 0) {
				selectedOwners.set(name.substr(0, dot), true);
				dot = name.indexOf(".", dot + 1);
			}
		}
		var lineCache:Array<SourceLineIndex> = [],
			index = tolerated.length;
		while (index-- > 0) {
			var fn = functions[index],
				diagnostic = tolerated[index],
				current = byPath.get(diagnostic.span.file.path),
				drop = current == null;
			if (!drop && fn != null) {
				if (selected.exists(fn))
					drop = true;
				else {
					var initOwner = compiler.semantic.InitializerUnit.ownerClass(fn);
					if (initOwner != null) {
						var classDecl = semantic.declarations.classes.header(initOwner);
						if (classDecl == null || selectedOwners.exists(initOwner)
							|| diagnostic.span.file.origin != current
							|| (classDecl.typeParameters.length > 0 && hasInferredField(classDecl)))
							drop = true;
					}
				}
			}
			var moved = drop || current == null ? null : relocated(diagnostic, current, lineCache);
			if (moved == null) {
				tolerated.splice(index, 1);
				functions.splice(index, 1);
			} else
				tolerated[index] = moved;
		}
	}

	/** Matches `ProgramTyper.hasInferredField`: only cached generic classes with inferred fields are refreshed. */
	static function hasInferredField(declaration:compiler.syntax.Ast.AstClass):Bool {
		for (field in declaration.fields)
			if (field.type == null && !field.isInline)
				return true;
		return false;
	}

	static function reselectTolerating(previous:SemanticProgram, semantic:SemanticProgram, program:AstProgram,
			selected:Map<String, Bool>):Void {
		var functions = previous.toleratedIn;
		if (functions == null)
			return;
		var moduleFunctions:Null<Map<String, Bool>> = null;
		for (fn in functions)
			if (fn != null && !selected.exists(fn)) {
				var initOwner = compiler.semantic.InitializerUnit.ownerClass(fn);
				if (initOwner != null) {
					var constructor = initOwner + ".new";
					if (semantic.methodInfo.exists(constructor))
						selected.set(constructor, true);
					continue;
				}
				if (semantic.methodInfo.exists(fn)) {
					selected.set(fn, true);
					continue;
				}
				if (moduleFunctions == null)
					moduleFunctions = [for (declared in program.functions) declared.name => true];
				// A function renamed or removed since has nothing to type again.
				if (moduleFunctions.exists(fn))
					selected.set(fn, true);
			}
	}

	static function buildLineIndex(file:compiler.core.Source.SourceFile):SourceLineIndex {
		var bytes = file.bytes,
			length = bytes.length,
			starts:Array<Int> = [],
			ends:Array<Int> = [],
			texts:Array<String> = [],
			byText:Map<String, Array<Int>> = [],
			start = 0;
		while (start <= length) {
			var end = start;
			while (end < length && bytes.get(end) != 10)
				end++;
			var text = bytes.getString(start, end - start);
			starts.push(start);
			ends.push(end);
			texts.push(text);
			var group = byText.get(text);
			if (group == null) {
				group = [];
				byText.set(text, group);
			}
			group.push(start);
			if (end == length)
				break;
			start = end + 1;
		}
		return {
			file: file,
			starts: starts,
			ends: ends,
			texts: texts,
			byText: byText
		};
	}

	static function lineIndexFor(file:compiler.core.Source.SourceFile,
			cache:Array<SourceLineIndex>):SourceLineIndex {
		for (entry in cache)
			if (entry.file == file)
				return entry;
		var built = buildLineIndex(file);
		cache.push(built);
		return built;
	}

	static function findLineRow(starts:Array<Int>, offset:Int):Int {
		var low = 0, high = starts.length - 1;
		while (low < high) {
			var mid = low + ((high - low + 1) >> 1);
			if (starts[mid] <= offset)
				low = mid;
			else
				high = mid - 1;
		}
		return low;
	}

	static function matchingMultiLines(bytes:haxe.io.Bytes, candidates:Null<Array<Int>>, line:haxe.io.Bytes,
			lineStart:Int, length:Int):Array<Int> {
		var result:Array<Int> = [];
		if (candidates == null)
			return result;
		for (start in candidates)
			if (start + length <= bytes.length
				&& (start + length == bytes.length || bytes.get(start + length) == 10)
				&& sameBytes(bytes, start, line, lineStart, length))
				result.push(start);
		return result;
	}

	static function sameBytes(left:haxe.io.Bytes, leftStart:Int, right:haxe.io.Bytes, rightStart:Int, length:Int):Bool {
		for (offset in 0...length)
			if (left.get(leftStart + offset) != right.get(rightStart + offset))
				return false;
		return true;
	}

	static function relocated(diagnostic:compiler.core.Diagnostic, current:compiler.core.Source.SourceFile,
			cache:Array<SourceLineIndex>):Null<compiler.core.Diagnostic> {
		var span = diagnostic.span, old = span.file;
		if (old == current)
			return diagnostic;
		var oldIndex = lineIndexFor(old, cache),
			currentIndex = lineIndexFor(current, cache),
			row = findLineRow(oldIndex.starts, span.start),
			lineStart = oldIndex.starts[row],
			lineEnd = oldIndex.ends[row],
			oldLines:Null<Array<Int>>,
			lines:Null<Array<Int>>;
		// The line is found again among the lines written the same: the same one of them when there are as many, else the
		// nearest.
		if (span.end <= lineEnd) {
			var text = oldIndex.texts[row];
			oldLines = oldIndex.byText.get(text);
			lines = currentIndex.byText.get(text);
		} else {
			var endRow = findLineRow(oldIndex.starts, span.end),
				spanLineEnd = oldIndex.ends[endRow],
				spanLength = spanLineEnd - lineStart,
				firstText = oldIndex.texts[row];
			oldLines = matchingMultiLines(old.bytes, oldIndex.byText.get(firstText), old.bytes, lineStart, spanLength);
			lines = matchingMultiLines(current.bytes, currentIndex.byText.get(firstText), old.bytes, lineStart,
				spanLength);
		}
		if (lines == null || lines.length == 0)
			return null;
		var best = -1;
		if (oldLines != null && lines.length == oldLines.length) {
			var position = oldLines.indexOf(lineStart);
			best = position >= 0 ? lines[position] : -1;
		}
		if (best < 0)
			for (start in lines)
				if (best < 0 || Math.abs(start - lineStart) < Math.abs(best - lineStart))
					best = start;
		var shift = best - lineStart,
			moved = new compiler.core.Diagnostic(diagnostic.code, diagnostic.message,
				current.span(span.start + shift, span.end + shift),
				diagnostic.severity, diagnostic.fixes, diagnostic.unresolvedName);
		for (note in diagnostic.notes)
			moved.notes.push(note);
		return moved;
	}

	/**
	 * After a typing that recovered from failed bodies, the selected modules get new semantic models with what typing found indexed,
	 * as a successful build would index it: the bodies that typed, the bodies that failed as far as they type
	 * (`TypingFailure.partial`), and the bodies an earlier build typed that this one kept. An editor then has the types the typer
	 * found everywhere, also around an error and in what the parser repaired. The build still fails; the models are only what the
	 * editor reads.
	 */
	static function indexRecoveredTyping(build:FrontendBuild, failure:TypingFailure):Void {
		rebuildSemanticIndex(build, failure.inferredFieldTypes);
		var context = build.context,
			owners = build.semanticAssembly.owners,
			selected = build.semanticAssembly.selected,
			found = failure.typed.concat(failure.partial),
			typedByName = [for (fn in found) fn.name => fn];
		for (fn in found) {
			var module = recoveredFunctionModule(build, fn, owners, typedByName, 0);
			if (module != null && build.reindexedModules.exists(module))
				indexRecoveredFunction(build, module, fn);
		}
		// What this build did not type is as the last build that typed it left it: not a body it selected, which it typed again,
		// whatever became of it, nor a lambda of one.
		for (module in build.reindexedModules.keys()) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn != null && fn.releasedReaches == null && !typedByName.exists(name)
						&& !selectedOrigin(fn, selected, state.units, 0)
						&& !FrontendLoweringPhase.defaultCopy(build, fn))
						indexRecoveredFunction(build, module, fn);
				}
		}
		indexCheckedBodies(build, failure.checkedBodies);
		// The unannotated declarations that typed keep the types the table gave them, beside the error.
		for (key => signature in failure.inferredSignatures) {
			var module = owners.get(key);
			if (module != null && build.reindexedModules.exists(module))
				recordInferredSignature(context, module, key, signature);
		}
		var models = modelsByClass(context, build.reindexedModules);
		for (key => type in failure.inferredFieldTypes) {
			var owning = models.get(QualifiedName.parentOrEmpty(key));
			if (owning != null)
				for (model in owning)
					model.index.recordInferredField(key, type);
		}
	}

	/** Indexes `fn`, a function of `module` a failed typing left, as `FrontendLoweringPhase.publishFunctions` indexes one. */
	static function indexRecoveredFunction(build:FrontendBuild, module:String,
			fn:compiler.types.TypedAst.TypedFunction):Void {
		var context = build.context,
			state = context.state.modules.get(module),
			model = state == null ? null : state.semanticModel,
			indexedBodies = context.indexedBodyModules;
		if (model == null)
			return;
		if (indexedBodies == null || indexedBodies.exists(module))
			model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
				context.state.semanticWorkspace.resolveEnumCaseId, build.token);
		else
			model.index.indexTypedSignature(fn, context.state.semanticWorkspace.resolveSymbolId);
	}

	/** Whether `fn` is a body of `selected`, or a lambda written in one, through the functions of `units`. */
	public static function selectedOrigin(fn:compiler.types.TypedAst.TypedFunction, selected:Map<String, Bool>,
			units:compiler.modules.ModuleUnits, depth:Int):Bool {
		if (selected.exists(fn.name))
			return true;
		var origin = fn.origin;
		if (origin == null || depth > 64)
			return false;
		if (selected.exists(origin))
			return true;
		var parent = units.typed(origin);
		return parent != null && selectedOrigin(parent, selected, units, depth + 1);
	}

	static function recordInferredSignature(context:CompilationContext, module:String, key:String,
			signature:compiler.types.DeclarationTypes.InferredSignature):Void {
		var state = context.state.modules.get(module),
			model = state == null ? null : state.semanticModel;
		if (model != null)
			model.index.recordInferredSignature(key, signature);
	}

	/** The module of a function a failed typing made, as `resolveFunctionModule` finds it, or null when its origin is not known. */
	static function recoveredFunctionModule(build:FrontendBuild, fn:compiler.types.TypedAst.TypedFunction,
			owners:Map<String, String>, typedByName:Map<String, compiler.types.TypedAst.TypedFunction>,
			depth:Int):Null<String> {
		if (owners.exists(fn.name))
			return owners.get(fn.name);
		var origin = fn.origin;
		if (origin == null || depth > 64)
			return null;
		if (owners.exists(origin))
			return owners.get(origin);
		var subject = build.subjectModule(origin);
		if (subject != null)
			return subject;
		var initializer = FrontendCompilation.initializerModule(origin, owners);
		if (initializer != null)
			return initializer;
		var parent = typedByName.get(origin);
		return parent == null ? null : recoveredFunctionModule(build, parent, owners, typedByName, depth + 1);
	}

	/** The types typing gave the unannotated fields of the typed program, by key. */
	public static function typedFieldTypes(build:FrontendBuild):Map<String, CompilerType> {
		var inferred = build.semanticAssembly.inferredDeclarations, result:Map<String, CompilerType> = [];
		for (classDecl in build.typed().classes)
			for (field in classDecl.fields)
				if (inferred.exists(classDecl.name + "." + field.name))
					result.set(classDecl.name + "." + field.name, field.type);
		return result;
	}

	/**
	 * New semantic models for the modules whose functions were selected, and for those whose model shows an unannotated field with
	 * another type than `fieldTypes` (the types typing gave, by key), with their type references indexed.
	 */
	public static function rebuildSemanticIndex(build:FrontendBuild, fieldTypes:Null<Map<String, CompilerType>>):Void {
		if (!build.indexSemantics) {
			build.reindexedModules = [];
			build.allocationAfterIndexRebuild = AllocationMeter.sample();
			return;
		}
		var context = build.context;
		var reindexedModules = indexedModules(build);
		if (build.indexSemantics && fieldTypes != null) {
			var classModules:Map<String, String> = [];
			for (name in build.names) {
				var state = context.state.modules.get(name), ast = state == null ? null : state.ast;
				if (ast != null)
					for (classDecl in ast.classes)
						classModules.set(ModuleCanonicalizer.typePath(name, ast.packageName, classDecl.name,
							classDecl.visibility), name);
			}
			for (key => type in fieldTypes) {
				var module = classModules.get(QualifiedName.parentOrEmpty(key));
				if (module == null || reindexedModules.exists(module))
					continue;
				var state = context.state.modules.get(module),
					model = state == null ? null : state.semanticModel,
					shown = model == null ? null : model.index.inferredFieldTypes.get(key);
				if (shown == null || SemanticSignature.type(shown) != SemanticSignature.type(type))
					reindexedModules.set(module, true);
			}
		}
		build.reindexedModules = reindexedModules;
		if (build.indexSemantics) {
			for (module in reindexedModules.keys()) {
				var state = context.state.writableState(module, build.rollbackModules);
				state.semanticModel = new compiler.semantic.SemanticModel(state.parsedAst(), state.source, state.name,
					state.revision, state.keptTokens());
				state.clearUnindexedBodies();
			}
			context.state.semanticWorkspace.invalidateResolutionCache();
			for (module in reindexedModules.keys()) {
				var state = context.state.modules.get(module);
				if (state != null) {
					var model = state.semanticModel;
					if (model != null)
						model.index.indexTypeReferences(context.state.semanticWorkspace.resolveTypeSymbolId,
							build.token);
				}
			}
		}
		build.allocationAfterIndexRebuild = AllocationMeter.sample();
	}

	/**
	 * The modules whose semantic models this build rebuilds before typing tells it of more (`rebuildSemanticIndex`): those that own
	 * a function or an interface default it selects; in a build that indexes semantics, also the program's own (not package code)
	 * whose snapshot is stale (`SemanticAssemblyResult.staleModules`), which may declare only types.
	 */
	static function indexedModules(build:FrontendBuild):Map<String, Bool> {
		var assembly = build.semanticAssembly, owners = assembly.owners, modules:Map<String, Bool> = [];
		for (name in assembly.selected.keys()) {
			var module = owners.get(name) ?? assembly.defaultUnits.get(name);
			if (module != null)
				modules.set(module, true);
		}
		if (build.indexSemantics) {
			for (module in assembly.staleModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null && !state.packageCode)
					modules.set(module, true);
			}
			// Modules restored from a disk build cache have no SemanticModel yet: build their declaration/type index
			// without re-typing their bodies so cross-module hover, completion and go-to-definition resolve them.
			for (name in build.names) {
				var state = build.context.state.modules.get(name);
				if (state != null && state.semanticModel == null)
					modules.set(name, true);
			}
		}
		return modules;
	}

	/**
	 * When an indexing analysis (such as `LanguageService`), or one whose caller reads the bodies itself
	 * (`AnalysisRequest.readsBodies`), warm-boots from a disk build cache, restored units carry released
	 * headers (`TypedFunction.releasedReaches != null`) without body expressions. Select those units for modules whose bodies
	 * must be indexed now so their locals and expressions are typed and indexed, while leaving untouched dependency and stdlib
	 * modules restored without re-typing. A caller that reads the bodies itself also gets those the module holds no typed function
	 * of: the store kept them, or no build reached them.
	 */
	static function selectReleasedIndexedBodies(build:FrontendBuild, selected:Map<String, Bool>):Void {
		var context = build.context,
			indexedBodies = context.indexedBodyModules,
			owners = build.semanticAssembly.owners;
		for (name in build.names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			if (indexedBodies != null) {
				if (!indexedBodies.exists(name))
					continue;
			} else if (state.source.isStandardLibrarySource || state.packageCode)
				continue;
			for (unitName => unit in state.units.all) {
				var typed = unit.typed;
				// A lambda is indexed with its enclosing body. Selecting it separately would mark it as
				// independently typed when publishing an otherwise unchanged restored module.
				if ((typed != null ? typed.releasedReaches != null : context.readsBodies)
					&& !LambdaName.is(unitName)
					&& owners.exists(unitName)
					&& !selected.exists(unitName))
					selected.set(unitName, true);
			}
		}
	}

	/**
	 * The interface defaults this build selects (`SemanticAssemblyResult.defaultUnits`), from its own declarations of them: a program
	 * kept from the last build (`SemanticProgram.replaceBodies`) keeps the bodies its interfaces had.
	 */
	static function selectedDefaults(build:FrontendBuild):Array<compiler.types.typing.ProgramTyper.SelectedDefault> {
		var assembly = build.semanticAssembly;
		if (Maps.isEmpty(assembly.defaultUnits))
			return [];
		var result:Array<compiler.types.typing.ProgramTyper.SelectedDefault> = [];
		for (declaration in assembly.canonicalProgram.interfaces)
			for (method in declaration.methods)
				if (method.isDefault == true && assembly.selected.exists(declaration.name + "." + method.name))
					result.push({contract: declaration, method: method});
		return result;
	}

	/** What `@:only` left out of the modules `names` for the build's target, by type and by `Type.member`. */
	static function leftOutDeclarations(context:CompilationContext,
			names:Array<String>):Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> {
		var result:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null)
				for (declaration in state.leftOut)
					result.set(declaration.member == null
						? declaration.type : declaration.type + "." + declaration.member,
						declaration);
		}
		return result;
	}

	/**
	 * What the typer takes of the build's declarations from the session: the declaration keys of each module, put in the session's
	 * database, the kept ones for a module that keeps its canonical declarations (`SessionState.declarationKeys`); and the signatures
	 * of the unannotated functions earlier builds typed (`ModuleSessionRecord.inferredSignatures`), read from the module that owns each, which
	 * the typer gives the functions it does not type again.
	 */
	static function keptDeclarations(context:CompilationContext, names:Array<String>, owners:Map<String, String>,
			typeUses:Map<String, compiler.types.typing.ProgramTypeUses>,
			?keepRegistrationSummary:compiler.types.typing.TypedProgramAssembler
		.KeptRegistrationSummary->Void):compiler.types.typing.ProgramTyper
		.KeptDeclarations {
		var state = context.state, kind = state.declarationKeys, moduleKeys = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null)
				continue;
			var id = state.inputs.moduleId(name), kept = kind.kept(id);
			if (kept == null
				|| !kept.madeFrom(module.canonicalClasses, module.canonicalAbstracts, module.canonicalEnums,
				module.canonicalInterfaces, module.canonicalProgramFunctions))
				kept = new compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys(module.canonicalClasses,
					module.canonicalAbstracts, module.canonicalEnums, module.canonicalInterfaces,
					module.canonicalProgramFunctions);
			moduleKeys.push(kind.put(state.queries, id, kept));
		}
		var modules = state.modules;
		function signature(key:String):Null<compiler.types.DeclarationTypes.InferredSignature> {
			var owner = owners.get(key), module = owner == null ? null : modules.get(owner);
			return module == null ? null : module.inferredSignature(key);
		}
		var session = context.session,
			keepsSession = session != null,
			previous = session == null ? null : session.programTypeUses;
		if (session != null && session.parallelSafetyCache == null)
			session.parallelSafetyCache = new compiler.types.analysis.ParallelSafetyChecker.ParallelSafetyCache();
		var parallelCache = session == null ? null : session.parallelSafetyCache,
			keptSummary = session == null || context.options.checkReuse ? null : session.registrationSummary;
		var typeUsesLookup:Null<String->Null<compiler.types.typing.ProgramTypeUses>> = null;
		if (previous != null) {
			var prev:Map<String, compiler.types.typing.ProgramTypeUses> = previous;
			typeUsesLookup = name -> prev.get(name);
		}
		var lastUnits = session == null ? null : session.programUnits;
		var hasRestoredFunctions = false;
		if (lastUnits == null)
			for (name in names) {
				var module = modules.get(name);
				if (module != null) {
					for (_ => unit in module.units.all)
						if (unit.typed != null) {
							hasRestoredFunctions = true;
							break;
						}
					if (hasRestoredFunctions)
						break;
				}
			}
		var forEachKeptFunction:Null<(compiler.types.TypedAst.TypedFunction->Void)->Void> = !hasRestoredFunctions ? null : visit -> {
			for (name in names) {
				var module = modules.get(name);
				if (module != null)
					for (_ => unit in module.units.all) {
						var fn = unit.typed;
						if (fn != null)
							visit(fn);
					}
			}
		};
		return {moduleKeys: moduleKeys,
			signature: signature,
			check: context.options.checkReuse,
			memberDemands: lastUnits == null ? null : lastUnits.unitNotes,
			forEachKeptFunction: forEachKeptFunction,
			typeUses: typeUsesLookup,
			keepTypeUses: keepsSession ? (name, uses) -> typeUses.set(name, uses) : null,
			keptFunction: name -> {
				var owner = owners.get(name), module = owner == null ? null : modules.get(owner);
				module == null ? null : module.units.typed(name);
			},
				declares: name -> owners.exists(name),
				parallelCache: parallelCache,
				registrationSummary: keptSummary,
				keepRegistrationSummary: keepsSession && !context.options.checkReuse ? keepRegistrationSummary : null};
	}

	/** Indexes the bodies this build checked alone (`FrontendBuild.checkedBodies`) in their modules. */
	static function indexCheckedBodies(build:FrontendBuild,
			bodies:Array<compiler.types.typing.TypingMetrics.CheckedBody>):Void {
		var context = build.context,
			assembly = build.semanticAssembly,
			indexedBodies = context.indexedBodyModules;
		for (body in bodies) {
			var module = assembly.owners.get(body.unit) ?? assembly.defaultUnits.get(body.unit);
			if (module == null || !build.reindexedModules.exists(module))
				continue;
			var state = context.state.modules.get(module), model = state == null ? null : state.semanticModel;
			if (model != null) {
				if (indexedBodies == null || indexedBodies.exists(module))
					model.index.indexTypedFunction(body.typed, context.state.semanticWorkspace.resolveSymbolId,
						context.state.semanticWorkspace.resolveEnumCaseId, build.token, body.ownerKind);
				else
					model.index.indexTypedSignature(body.typed, context.state.semanticWorkspace.resolveSymbolId);
			}
		}
	}

	public static function publishIndex(build:FrontendBuild):Void {
		if (build.indexSemantics) {
			indexTypedInitializers(build.context, build.typed(), build.reindexedModules);
			indexCheckedBodies(build, build.checkedBodies);
			// An unannotated function's signature, as the table gave it, also where this build did not index its body.
			for (module in build.reindexedModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null) {
					var model = state.semanticModel;
					if (model != null)
						for (unit in state.units.all)
							if (unit.typed != null && unit.typed.releasedReaches != null)
								model.index.indexTypedSignature(unit.typed,
									build.context.state.semanticWorkspace.resolveSymbolId);
					var record = state.sessionRecord;
					if (record != null)
						for (key => signature in record.inferredSignatures)
							recordInferredSignature(build.context, module, key, signature);
				}
			}
			// A compile that keeps no session keeps no signatures in its modules: this build's are all they have.
			if (build.context.session == null) {
				var owners = build.semanticAssembly.owners;
				for (key => signature in build.inferredSignatures) {
					var module = owners.get(key);
					if (module != null && build.reindexedModules.exists(module))
						recordInferredSignature(build.context, module, key, signature);
				}
			}
		}
		build.allocationAfterIndexPublication = AllocationMeter.sample();
	}

	/**
	 * What unchanged cached functions, and the generated functions they call, still take from the previous typed program:
	 * generic owners and the other generated classes (no source declares them) they refer to, and the static fields they read.
	 */
	static function retainedFromPrevious(context:CompilationContext, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>, lowerToIr:Bool):Null<RetainedFromPrevious> {
		var previous = context.state.typedDeclarations;
		if (previous == null)
			return null;
		var facts = context.state.declarationFacts;
		var session = context.session;
		if (lowerToIr && session != null) {
			var cached = retainedFromPreviousCached(context, session, previous, modules, selected, invalidated, owners,
				facts);
			if (cached != null)
				return cached;
		}
		var result:Map<String, Bool> = [],
			retainedEnums:Map<String, Bool> = [];
		// As pruning keeps them (`pruneModule`): not typed again, and neither the helper nor its origin invalidated.
		var helpers:Map<String, compiler.types.TypedAst.TypedFunction> = [];
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name in ModuleFunctionEdges.madeHelpers(state).keys()) {
					var fn = state.units.typed(name);
					if (fn != null && !selected.exists(name) && !invalidated.exists(name)
						&& (fn.origin == null || !invalidated.exists(fn.origin))) {
						var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
							name));
						if (record != null && record.standalone)
							helpers.set(name, fn);
					}
				}
		}
		// A generic owner specialization is a unit like a helper: the last build's is kept while nothing it read changed since. It
		// is typed as a whole, its methods with it, and each method keeps a record of its own: one of them invalidated (a function
		// specialization it calls was) types the owner again, which asks again for what its methods call.
		var specializations:Map<String, compiler.types.typing.RetainedFromPrevious.OwnerSpecialization> = [],
			kept = session == null ? null : session.ownerSpecializations;
		function methodInvalidated(entry:compiler.types.TypedAst.TypedClass):Bool {
			for (method in entry.methods)
				if (invalidated.exists(method.name))
					return true;
			return false;
		}
		// Only a session keeps the specializations it typed.
		if (kept != null)
			for (entry in previous.classes)
				if (entry.specializationOrigin != null) {
					var specialization = kept.kept(IrSymbol.of(entry.name).id),
						record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
							entry.name));
					if (specialization != null && specialization.typed == entry && record != null
						&& !invalidated.exists(entry.name) && !methodInvalidated(entry))
						specializations.set(entry.name, specialization);
				}
		// A generated class is named as one (`ModuleFunctionEdges.generatedTypeName`): a source declaration removed by this edit is
		// absent from the new program too, and is not one.
		var known:Map<String, Bool> = [
			for (entry in previous.classes)
				if (entry.specializationOrigin != null
				|| ModuleFunctionEdges.generatedTypeName(entry.name)) entry.name => true
		],
			knownEnums:Map<String, Bool> = [
				for (entry in previous.enums)
					if (entry.specializationOrigin != null) entry.name => true
			];
		if (Maps.isEmpty(known) && Maps.isEmpty(knownEnums))
			return {
				declarations: previous,
				classes: result,
				enums: retainedEnums,
				helpers: helpers,
				specializations: specializations
			};
		// A type-only request has no complete IR graph to inspect.
		if (!lowerToIr)
			return {
				declarations: previous,
				classes: known,
				enums: knownEnums,
				helpers: helpers,
				specializations: specializations
			};
		if (context.options.checkReuse)
			for (names in [known, knownEnums])
				for (name in names.keys())
					if (!ModuleFunctionEdges.generatedTypeName(name))
						throw new InternalError('generated type "$name" is not named as one');
		// Every function that stays in the program counts, not only those a source function reaches: later IR passes rewrite
		// the cached bodies (a call to a key path helper is inlined into its callers), so the helpers and generated bodies
		// left behind are the ones that still name the classes and static fields they need. The methods of a generated class
		// and the helpers of an enum specialization are the exception: they name their own type, so they count only once
		// something else retains it. So is a generic function's specialization, with what was made inside it: it stays only
		// while a caller that stays asks for it (`programUnits`), so it counts once the record of a unit that is kept
		// names it. A function that belongs to none of these and names no generated type has nothing to retain, so only the
		// functions a module's edges list are read (`ModuleFunctionEdges`).
		var membersByOwner:Map<String, Array<RetentionEntry>> = [],
			membersByEnum:Map<String, Array<RetentionEntry>> = [],
			membersBySpecialization:Map<String, Array<RetentionEntry>> = [],
			enumsByHash:Map<String, String> = [];
		function addMember(table:Map<String, Array<RetentionEntry>>, owner:String, member:RetentionEntry):Void {
			var members = table.get(owner);
			if (members == null) {
				members = [];
				table.set(owner, members);
			}
			members.push(member);
		}
		for (name in knownEnums.keys()) {
			var hash = EnumRuntimeType.specializationHash(name);
			if (hash != null)
				enumsByHash.set(hash, name);
		}
		var anySelected = !Maps.isEmpty(selected),
			irFacts = context.session == null ? null : context.session.unitIrFacts,
			calledAgain = helpersMadeAgain(context.state, modules, selected, invalidated, owners, irFacts);
		var pending:Array<RetentionEntry> = [];
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => entry in ModuleFunctionEdges.retention(state, irFacts)) {
					if (anySelected && typedAgainIn(state, selected, name))
						continue;
					var helperOf = entry.enumHash == null ? null : enumsByHash.get(entry.enumHash);
					if (entry.owner != null)
						addMember(membersByOwner, entry.owner, entry);
					else if (helperOf != null)
						addMember(membersByEnum, helperOf, entry);
					else if (entry.specialization != null)
						addMember(membersBySpecialization, entry.specialization, entry);
					else if (entry.mentions != null && (!calledAgain.exists(name) || calledAgain.get(name)))
						pending.push(entry);
				}
		}
		var reachedUnits:Map<String, Bool> = [];
		function reach(record:Null<compiler.semantic.DeclarationFacts.UnitReads>):Void {
			var asked = record == null ? null : record.specializations;
			if (asked != null)
				for (fact in asked) {
					var unit = facts.name(fact);
					if (reachedUnits.exists(unit))
						continue;
					reachedUnits.set(unit, true);
					var members = membersBySpecialization.get(unit);
					if (members != null)
						for (member in members)
							pending.push(member);
					reach(facts.unitRecord(fact));
				}
		}
		function reachFrom(unit:String):Void
			reach(facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit)));
		// The kept units ask for the specializations their records name: a unit typed again asks while it is typed, a
		// specialization or a specialized owner's member only once it is reached, and a function its module no longer declares
		// not at all.
		var inBuild:Map<String, Bool> = [for (module in modules) module => true];
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record == null || record.specializations == null || !inBuild.exists(record.module))
				continue;
			var unit = facts.name(id),
				holder = context.state.modules.get(record.module),
				fn = holder == null ? null : holder.units.typed(unit);
			if (selected.exists(unit) || invalidated.exists(unit)
				|| compiler.semantic.GeneratedNames.isOwnerSpecialization(unit)
				|| fn != null && (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
				|| fn.originKind == null && !owners.exists(unit)))
				continue;
			reach(record);
		}
		function retain(className:String):Void {
			if (result.exists(className))
				return;
			result.set(className, true);
			var members = membersByOwner.get(className);
			if (members != null)
				for (member in members)
					pending.push(member);
			reachFrom(className);
		}
		function retainEnum(enumName:String):Void {
			if (retainedEnums.exists(enumName))
				return;
			retainedEnums.set(enumName, true);
			var members = membersByEnum.get(enumName);
			if (members != null)
				for (member in members)
					pending.push(member);
		}
		while (true) {
			var entry = pending.pop();
			if (entry == null)
				break;
			// A specialized owner's member asks for what its body calls once the owner is retained.
			if (entry.owner != null)
				reachFrom(entry.name);
			var named = entry.mentions;
			if (named == null)
				continue;
			for (target in named.classes)
				if (known.exists(target))
					retain(target);
			for (target in named.enums)
				if (knownEnums.exists(target))
					retainEnum(target);
		}
		return {
			declarations: previous,
			classes: result,
			enums: retainedEnums,
			helpers: helpers,
			specializations: specializations
		};
	}

	/** The specializations the session kept, for the typer to take while nothing they read changed; null without a session. */
	static function previousSpecialization(session:Null<SessionScope>):Null<String->Null<compiler.types.typing.RetainedFromPrevious.OwnerSpecialization>> {
		if (session == null)
			return null;
		var kept = session.ownerSpecializations;
		return name -> kept.kept(IrSymbol.of(name).id);
	}

	/**
	 * Incremental version of `retainedFromPrevious` for warm sessions: caches per-module helper/retention summaries and
	 * reference-counted root retained types on `SessionScope.retentionCache`, refreshing only modules whose `ModuleState`
	 * changed since the cache was last updated. Returns null if an excluded unit's owning module cannot be resolved.
	 */
	static function retainedFromPreviousCached(context:CompilationContext, scope:SessionScope,
			previous:compiler.types.TypedDeclarations, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>,
			facts:compiler.semantic.DeclarationFacts):Null<RetainedFromPrevious> {
		var session = context.state,
			cache = scope.retentionCache,
			unitAspect = compiler.semantic.DeclarationFacts.FactAspect.Unit;
		function resolveExcludedModules():Null<Map<String, Bool>> {
			var excluded:Map<String, Bool> = [];
			function mark(name:String):Bool {
				var mod = owners.get(name);
				if (mod == null) {
					var id = facts.existing(unitAspect, name);
					var rec = id >= 0 ? facts.unitRecord(id) : null;
					if (rec != null)
						mod = rec.module;
				}
				if (mod == null)
					mod = FrontendCompilation.initializerModule(name, owners);
				if (mod == null)
					return false;
				excluded.set(mod, true);
				return true;
			}
			for (name in selected.keys())
				if (!mark(name))
					return null;
			for (name in invalidated.keys())
				if (!mark(name))
					return null;
			return excluded;
		}
		var excludedModules = resolveExcludedModules();
		if (excludedModules == null)
			return null;

		function incStr(table:Map<String, Int>, key:String):Void {
			var current = table.get(key);
			table.set(key, current == null ? 1 : current + 1);
		}
		function decStr(table:Map<String, Int>, key:String):Void {
			var current = table.get(key);
			if (current == null || current <= 1)
				table.remove(key);
			else
				table.set(key, current - 1);
		}
		function incInt(table:Map<Int, Int>, key:Int):Void {
			var current = table.get(key);
			table.set(key, current == null ? 1 : current + 1);
		}
		function decInt(table:Map<Int, Int>, key:Int):Void {
			var current = table.get(key);
			if (current == null || current <= 1)
				table.remove(key);
			else
				table.set(key, current - 1);
		}
		function addModMember(table:Map<String, Map<String, Array<RetentionEntry>>>, key:String, module:String,
				entry:RetentionEntry, addedKeys:Array<String>, seenKeys:Map<String, Bool>):Void {
			var byMod = table.get(key);
			if (byMod == null) {
				byMod = [];
				table.set(key, byMod);
			}
			var list = byMod.get(module);
			if (list == null) {
				list = [];
				byMod.set(module, list);
			}
			list.push(entry);
			if (!seenKeys.exists(key)) {
				seenKeys.set(key, true);
				addedKeys.push(key);
			}
		}
		function removeModSummary(target:RetentionCache, module:String):Void {
			var old = target.summaries.get(module);
			if (old == null)
				return;
			target.summaries.remove(module);
			for (h in old.helpers)
				target.allHelpers.remove(h.name);
			for (key in old.ownerKeys) {
				var byMod = target.membersByOwner.get(key);
				if (byMod != null) {
					byMod.remove(module);
					if (Maps.isEmpty(byMod))
						target.membersByOwner.remove(key);
				}
			}
			for (key in old.enumKeys) {
				var byMod = target.membersByEnum.get(key);
				if (byMod != null) {
					byMod.remove(module);
					if (Maps.isEmpty(byMod))
						target.membersByEnum.remove(key);
				}
			}
			for (key in old.specKeys) {
				var byMod = target.membersBySpecialization.get(key);
				if (byMod != null) {
					byMod.remove(module);
					if (Maps.isEmpty(byMod))
						target.membersBySpecialization.remove(key);
				}
			}
			for (c in old.rootClasses)
				decStr(target.rootClassCounts, c);
			for (e in old.rootEnums)
				decStr(target.rootEnumCounts, e);
			for (s in old.rootSpecs)
				decInt(target.rootSpecCounts, s);
		}
		function indexModule(target:RetentionCache, module:String, state:ModuleState,
				candidateSpecIds:Null<Array<Int>>, hasKnown:Bool):Void {
			var modHelpers:Array<RetentionHelperEntry> = [];
			for (name in ModuleFunctionEdges.madeHelpers(state).keys()) {
				var fn = state.units.typed(name);
				if (fn != null) {
					var typedFn:TypedFunction = fn;
					var record = facts.unitRecord(facts.existing(unitAspect, name));
					if (record != null && record.standalone) {
						modHelpers.push({name: name, fn: typedFn});
						target.allHelpers.set(name, typedFn);
					}
				}
			}
			var rootEntries:Array<RetentionEntry> = [],
				ownerKeys:Array<String> = [],
				enumKeys:Array<String> = [],
				specKeys:Array<String> = [],
				seenOwner:Map<String, Bool> = [],
				seenEnum:Map<String, Bool> = [],
				seenSpec:Map<String, Bool> = [],
				rootClasses:Array<String> = [],
				seenRootClass:Map<String, Bool> = [],
				rootEnums:Array<String> = [],
				seenRootEnum:Map<String, Bool> = [],
				specUnitIds:Array<Int> = [],
				rootSpecs:Array<Int> = [],
				seenRootSpec:Map<Int, Bool> = [];
			if (hasKnown) {
				for (_ => entry in ModuleFunctionEdges.retention(state, scope.unitIrFacts)) {
					var helperOf = entry.enumHash == null ? null : target.enumsByHash.get(entry.enumHash);
					if (entry.owner != null)
						addModMember(target.membersByOwner, entry.owner, module, entry, ownerKeys, seenOwner);
					else if (helperOf != null)
						addModMember(target.membersByEnum, helperOf, module, entry, enumKeys, seenEnum);
					else if (entry.specialization != null)
						addModMember(target.membersBySpecialization, entry.specialization, module, entry, specKeys,
							seenSpec);
					else {
						var mentions = entry.mentions;
						if (mentions != null) {
							rootEntries.push(entry);
							for (cls in mentions.classes)
								if (target.known.exists(cls) && !seenRootClass.exists(cls)) {
									seenRootClass.set(cls, true);
									rootClasses.push(cls);
									incStr(target.rootClassCounts, cls);
								}
							for (en in mentions.enums)
								if (target.knownEnums.exists(en) && !seenRootEnum.exists(en)) {
									seenRootEnum.set(en, true);
									rootEnums.push(en);
									incStr(target.rootEnumCounts, en);
								}
						}
					}
				}
				if (candidateSpecIds != null) {
					var seenId:Map<Int, Bool> = [];
					for (id in candidateSpecIds) {
						if (id < 0 || seenId.exists(id))
							continue;
						seenId.set(id, true);
						var record = facts.unitRecord(id);
						var specs = record == null ? null : record.specializations;
						if (record == null || specs == null || record.module != module)
							continue;
						var unit = facts.name(id), fn = state.units.typed(unit);
						if (compiler.semantic.GeneratedNames.isOwnerSpecialization(unit)
							|| fn != null && (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
							|| fn.originKind == null && !owners.exists(unit)))
							continue;
						specUnitIds.push(id);
						for (factId in specs)
							if (!seenRootSpec.exists(factId)) {
								seenRootSpec.set(factId, true);
								rootSpecs.push(factId);
								incInt(target.rootSpecCounts, factId);
							}
					}
				}
			}
			target.moduleStates.set(module, state);
			if (modHelpers.length > 0 || rootEntries.length > 0 || ownerKeys.length > 0 || enumKeys.length > 0
				|| specKeys.length > 0 || specUnitIds.length > 0)
				target.summaries.set(module, {
					helpers: modHelpers,
					rootEntries: rootEntries,
					ownerKeys: ownerKeys,
					enumKeys: enumKeys,
					specKeys: specKeys,
					rootClasses: rootClasses,
					rootEnums: rootEnums,
					specUnitIds: specUnitIds,
					rootSpecs: rootSpecs
				});
		}

		var needRebuild = cache == null
			|| cache.declarationsChangedAt != facts.declarationsChangedAt
			|| !SessionState.sameDependencies(cache.moduleOrder, modules);
		var refreshedHelperMods:Null<Map<String, Bool>> = null;
		if (!needRebuild && cache != null && cache.declarations != previous) {
			var knownCount = 0, nextSpecialized:Array<compiler.types.TypedAst.TypedClass> = [];
			for (entry in previous.classes)
				if (entry.specializationOrigin != null) {
					if (!cache.known.exists(entry.name)) {
						needRebuild = true;
						break;
					}
					knownCount++;
					nextSpecialized.push(entry);
				} else if (ModuleFunctionEdges.generatedTypeName(entry.name)) {
					if (!cache.known.exists(entry.name)) {
						needRebuild = true;
						break;
					}
					knownCount++;
				}
			if (!needRebuild && knownCount != cache.knownCount)
				needRebuild = true;
			if (!needRebuild) {
				var enumCount = 0;
				for (entry in previous.enums)
					if (entry.specializationOrigin != null) {
						if (!cache.knownEnums.exists(entry.name)) {
							needRebuild = true;
							break;
						}
						enumCount++;
					}
				if (!needRebuild && enumCount != cache.knownEnumCount)
					needRebuild = true;
			}
			if (!needRebuild) {
				cache.declarations = previous;
				cache.specializedClasses = nextSpecialized;
			}
		}
		var activeCache:RetentionCache;
		if (needRebuild || cache == null) {
			var specializedClasses:Array<compiler.types.TypedAst.TypedClass> = [],
				known:Map<String, Bool> = [],
				knownCount = 0,
				knownEnums:Map<String, Bool> = [],
				knownEnumCount = 0,
				enumsByHash:Map<String, String> = [];
			for (entry in previous.classes) {
				if (entry.specializationOrigin != null) {
					specializedClasses.push(entry);
					if (!known.exists(entry.name)) {
						known.set(entry.name, true);
						knownCount++;
					}
				} else if (ModuleFunctionEdges.generatedTypeName(entry.name)) {
					if (!known.exists(entry.name)) {
						known.set(entry.name, true);
						knownCount++;
					}
				}
			}
			for (entry in previous.enums)
				if (entry.specializationOrigin != null) {
					if (!knownEnums.exists(entry.name)) {
						knownEnums.set(entry.name, true);
						knownEnumCount++;
					}
					var hash = EnumRuntimeType.specializationHash(entry.name);
					if (hash != null)
						enumsByHash.set(hash, entry.name);
				}
			var hasKnown = !Maps.isEmpty(known) || !Maps.isEmpty(knownEnums);
			var inBuild:Map<String, Bool> = [for (module in modules) module => true];
			var next = new RetentionCache(previous, facts.declarationsChangedAt, modules.copy(), inBuild,
				specializedClasses, known, knownCount, knownEnums, knownEnumCount, enumsByHash, facts.resultLimit);
			var initialSpecIds:Map<String, Array<Int>> = [];
			if (hasKnown)
				for (id in 0...facts.resultLimit) {
					var record = facts.unitRecord(id);
					if (record == null || record.specializations == null || !inBuild.exists(record.module))
						continue;
					var list = initialSpecIds.get(record.module);
					if (list == null) {
						list = [];
						initialSpecIds.set(record.module, list);
					}
					list.push(id);
				}
			for (module in modules) {
				var state = session.modules.get(module);
				if (state != null)
					indexModule(next, module, state, initialSpecIds.get(module), hasKnown);
			}
			activeCache = next;
			scope.retentionCache = activeCache;
		} else {
			activeCache = cache;
			var hasKnown = !Maps.isEmpty(activeCache.known) || !Maps.isEmpty(activeCache.knownEnums);
			var dirtyStateModules:Map<String, Bool> = [];
			var newSpecIdsByMod:Null<Map<String, Array<Int>>> = null;
			if (hasKnown && facts.resultLimit > activeCache.factsResultLimit) {
				for (id in activeCache.factsResultLimit...facts.resultLimit) {
					var record = facts.unitRecord(id);
					if (record == null || record.specializations == null || !activeCache.inBuild.exists(record.module))
						continue;
					dirtyStateModules.set(record.module, true);
					if (newSpecIdsByMod == null)
						newSpecIdsByMod = [];
					var list = newSpecIdsByMod.get(record.module);
					if (list == null) {
						list = [];
						newSpecIdsByMod.set(record.module, list);
					}
					list.push(id);
				}
			}
			activeCache.factsResultLimit = facts.resultLimit;
			for (module in modules) {
				var state = session.modules.get(module);
				if (state != activeCache.moduleStates.get(module))
					dirtyStateModules.set(module, true);
			}
			for (module in dirtyStateModules.keys()) {
				var oldSummary = activeCache.summaries.get(module);
				var candidateIds:Null<Array<Int>> = null;
				if (hasKnown) {
					var ids:Array<Int> = oldSummary == null ? [] : oldSummary.specUnitIds.copy();
					var extra = newSpecIdsByMod == null ? null : newSpecIdsByMod.get(module);
					if (extra != null)
						for (id in extra)
							ids.push(id);
					var state = session.modules.get(module);
					if (state != null) {
						for (unitName in state.units.all.keys()) {
							var id = facts.existing(unitAspect, unitName);
							if (id >= 0)
								ids.push(id);
						}
						for (cls in state.canonicalClasses)
							for (field in cls.fields)
								if (field.isStatic && field.initializer != null) {
									var id = facts.existing(unitAspect, cls.name + "." + field.name);
									if (id >= 0)
										ids.push(id);
								}
						for (iface in state.canonicalInterfaces)
							for (method in iface.methods)
								if (method.isDefault == true) {
									var id = facts.existing(unitAspect, iface.name + "." + method.name);
									if (id >= 0)
										ids.push(id);
								}
					}
					candidateIds = ids;
				}
				removeModSummary(activeCache, module);
				activeCache.helperCallsByModule.remove(module);
				if (refreshedHelperMods == null)
					refreshedHelperMods = [];
				refreshedHelperMods.set(module, true);
				var state = session.modules.get(module);
				if (state != null)
					indexModule(activeCache, module, state, candidateIds, hasKnown);
				else
					activeCache.moduleStates.remove(module);
			}
		}

		var helpers:Map<String, compiler.types.TypedAst.TypedFunction> = [];
		for (name => fn in activeCache.allHelpers)
			if (!selected.exists(name) && !invalidated.exists(name)
				&& (fn.origin == null || !invalidated.exists(fn.origin)))
				helpers.set(name, fn);

		var specializations:Map<String, compiler.types.typing.RetainedFromPrevious.OwnerSpecialization> = [],
			kept = scope.ownerSpecializations;
		function methodInvalidated(entry:compiler.types.TypedAst.TypedClass):Bool {
			for (method in entry.methods)
				if (invalidated.exists(method.name))
					return true;
			return false;
		}
		for (entry in activeCache.specializedClasses) {
			var specialization = kept.kept(IrSymbol.of(entry.name).id),
				record = facts.unitRecord(facts.existing(unitAspect, entry.name));
			if (specialization != null && specialization.typed == entry && record != null
				&& !invalidated.exists(entry.name) && !methodInvalidated(entry))
				specializations.set(entry.name, specialization);
		}

		var result:Map<String, Bool> = [],
			retainedEnums:Map<String, Bool> = [];
		if (Maps.isEmpty(activeCache.known) && Maps.isEmpty(activeCache.knownEnums))
			return {
				declarations: previous,
				classes: result,
				enums: retainedEnums,
				helpers: helpers,
				specializations: specializations
			};
		if (context.options.checkReuse)
			for (names in [activeCache.known, activeCache.knownEnums])
				for (name in names.keys())
					if (!ModuleFunctionEdges.generatedTypeName(name))
						throw new InternalError('generated type "$name" is not named as one');

		// A shared helper is held by its subject's module, not by the code that uses it: one that code typed again used counts only
		// where something that stays still uses it, so its module's entries are filtered one by one as the typed modules' are.
		var usedAgain = ModuleFunctionEdges.usedByTypedAgain(session.modules, selectedModules(selected, owners).keys(),
			(holder, name) -> typedAgainIn(holder, selected, name), facts, scope.unitIrFacts);
		for (holder in usedAgain)
			excludedModules.set(holder, true);
		var anySelected = !Maps.isEmpty(selected),
			calledAgain = helpersMadeAgain(session, modules, selected, invalidated, owners, scope.unitIrFacts,
				activeCache,
				excludedModules, anySelected, refreshedHelperMods, context.options.checkReuse, usedAgain),
			pending:Array<RetentionEntry> = [],
			reachedUnits:Map<String, Bool> = [];

		var excluded:Map<String, Bool> = excludedModules;
		function reachFact(fact:Int):Void {
			var unit = facts.name(fact);
			if (reachedUnits.exists(unit))
				return;
			reachedUnits.set(unit, true);
			var byMod = activeCache.membersBySpecialization.get(unit);
			if (byMod != null)
				for (mod => entries in byMod) {
					var skipMod = anySelected && excluded.exists(mod),
						holder = skipMod ? session.modules.get(mod) : null;
					for (member in entries)
						if (!skipMod || holder == null)
							pending.push(member);
						else if (!typedAgainIn(holder, selected, member.name))
							pending.push(member);
				}
			var nextRec = facts.unitRecord(fact), asked = nextRec == null ? null : nextRec.specializations;
			if (asked != null)
				for (nextFact in asked)
					reachFact(nextFact);
		}
		function reach(record:Null<compiler.semantic.DeclarationFacts.UnitReads>):Void {
			var asked = record == null ? null : record.specializations;
			if (asked != null)
				for (fact in asked)
					reachFact(fact);
		}
		function reachFrom(unit:String):Void
			reach(facts.unitRecord(facts.existing(unitAspect, unit)));
		function retain(className:String):Void {
			if (result.exists(className))
				return;
			result.set(className, true);
			var byMod = activeCache.membersByOwner.get(className);
			if (byMod != null)
				for (mod => entries in byMod) {
					var skipMod = anySelected && excluded.exists(mod),
						holder = skipMod ? session.modules.get(mod) : null;
					for (member in entries)
						if (!skipMod || holder == null)
							pending.push(member);
						else if (!typedAgainIn(holder, selected, member.name))
							pending.push(member);
				}
			reachFrom(className);
		}
		function retainEnum(enumName:String):Void {
			if (retainedEnums.exists(enumName))
				return;
			retainedEnums.set(enumName, true);
			var byMod = activeCache.membersByEnum.get(enumName);
			if (byMod != null)
				for (mod => entries in byMod) {
					var skipMod = anySelected && excluded.exists(mod),
						holder = skipMod ? session.modules.get(mod) : null;
					for (member in entries)
						if (!skipMod || holder == null)
							pending.push(member);
						else if (!typedAgainIn(holder, selected, member.name))
							pending.push(member);
				}
		}

		// Compute excluded modules' contributions so non-excluded modules' roots are retained in O(|retained types|).
		var excludedClassCounts:Map<String, Int> = [],
			excludedEnumCounts:Map<String, Int> = [],
			excludedSpecCounts:Map<Int, Int> = [];
		for (mod in excludedModules.keys()) {
			var summary = activeCache.summaries.get(mod);
			if (summary == null)
				continue;
			for (c in summary.rootClasses)
				incStr(excludedClassCounts, c);
			for (e in summary.rootEnums)
				incStr(excludedEnumCounts, e);
			for (s in summary.rootSpecs)
				incInt(excludedSpecCounts, s);
		}
		for (className => count in activeCache.rootClassCounts) {
			var excl = excludedClassCounts.get(className);
			if (excl == null || count > excl)
				retain(className);
		}
		for (enumName => count in activeCache.rootEnumCounts) {
			var excl = excludedEnumCounts.get(enumName);
			if (excl == null || count > excl)
				retainEnum(enumName);
		}
		for (factId => count in activeCache.rootSpecCounts) {
			var excl = excludedSpecCounts.get(factId);
			if (excl == null || count > excl)
				reachFact(factId);
		}
		// Apply exact per-entry filtering for the excluded module(s).
		for (mod in excludedModules.keys()) {
			var summary = activeCache.summaries.get(mod), state = session.modules.get(mod);
			if (summary == null || state == null)
				continue;
			for (entry in summary.rootEntries) {
				if (anySelected && typedAgainIn(state, selected, entry.name))
					continue;
				if (calledAgain.get(entry.name) == false)
					continue;
				pending.push(entry);
			}
			for (id in summary.specUnitIds) {
				var record = facts.unitRecord(id);
				if (record == null || record.specializations == null)
					continue;
				var unit = facts.name(id);
				if (selected.exists(unit) || invalidated.exists(unit))
					continue;
				reach(record);
			}
		}
		while (true) {
			var entry = pending.pop();
			if (entry == null)
				break;
			// A specialized owner's member asks for what its body calls once the owner is retained.
			if (entry.owner != null)
				reachFrom(entry.name);
			var named = entry.mentions;
			if (named == null)
				continue;
			for (target in named.classes)
				if (activeCache.known.exists(target))
					retain(target);
			for (target in named.enums)
				if (activeCache.knownEnums.exists(target))
					retainEnum(target);
		}
		return {
			declarations: previous,
			classes: result,
			enums: retainedEnums,
			helpers: helpers,
			specializations: specializations
		};
	}

	/**
	 * The helpers made for a function this build types again, directly or for such a helper, and the shared helpers such a function
	 * used (`ModuleFunctionEdges.usedByTypedAgain`), each with whether it still counts for `retainedFromPrevious`. Typing the function
	 * makes the helper again if it still asks for it, and asks then for what the helper names; otherwise the prune keeps the helper
	 * only for a unit that stays and asked for it (`ProgramUnits`, after typing), which before typing `ModuleFunctionEdges.stillCalled`
	 * estimates from the calls, so only then does it count before typing. A helper made for a function is held by its module, so
	 * only the modules of the functions typed again are read for those.
	 */
	static function helpersMadeAgain(session:SessionState, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>,
			irFacts:Null<compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>>, ?cache:RetentionCache,
			?excludedModules:Map<String, Bool>, anySelected:Bool = false,
			?refreshedHelperMods:Map<String, Bool>, checkReuse:Bool = false,
			?usedAgain:Map<String, String>):Map<String, Bool> {
		var result:Map<String, Bool> = [], holders = selectedModules(selected, owners);
		for (module in holders.keys()) {
			var state = session.modules.get(module);
			if (state == null)
				continue;
			var modState:ModuleState = state;
			function madeAgain(fn:compiler.types.TypedAst.TypedFunction):Bool {
				var origin = fn.origin;
				if (fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Helper || origin == null)
					return false;
				if (typedAgainIn(modState, selected, origin))
					return true;
				var parent = modState.units.typed(origin);
				return parent != null && madeAgain(parent);
			}
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (madeAgain(fn))
					result.set(name, false);
			}
		}
		if (usedAgain == null)
			usedAgain = ModuleFunctionEdges.usedByTypedAgain(session.modules, holders.keys(),
				(holder, name) -> typedAgainIn(holder, selected, name), session.declarationFacts, irFacts);
		for (helper in usedAgain.keys())
			result.set(helper, false);
		if (!Maps.isEmpty(result)) {
			var needsStillCalled = checkReuse || cache == null || excludedModules == null;
			if (!needsStillCalled && cache != null && excludedModules != null) {
				for (mod in excludedModules.keys()) {
					var summary = cache.summaries.get(mod), state = session.modules.get(mod);
					if (summary == null || state == null)
						continue;
					for (entry in summary.rootEntries)
						if (!(anySelected && typedAgainIn(state, selected, entry.name)) && result.exists(entry.name)) {
							needsStillCalled = true;
							break;
						}
					if (needsStillCalled)
						break;
				}
			}
			if (needsStillCalled) {
				var called = cache != null ? ModuleFunctionEdges.stillCalledCached(session.modules, modules.copy(),
					(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated,
					session.declarationFacts, irFacts, cache.helperCallsByModule,
					refreshedHelperMods) : ModuleFunctionEdges.stillCalled(session.modules, modules.copy(),
					(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated,
					session.declarationFacts, irFacts);
				if (checkReuse && cache != null) {
					var fresh = ModuleFunctionEdges.stillCalled(session.modules, modules.copy(),
						(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated,
						session.declarationFacts, irFacts);
					for (key in called.keys())
						if (!fresh.exists(key))
							throw new InternalError('--check-reuse: cached stillCalled kept "$key" which fresh does not');
					for (key in fresh.keys())
						if (!called.exists(key))
							throw new InternalError('--check-reuse: cached stillCalled missed "$key" which fresh keeps');
				}
				for (name in called.keys())
					if (result.exists(name))
						result.set(name, true);
			}
		}
		return result;
	}

	/** The modules holding the functions of `selected`. */
	static function selectedModules(selected:Map<String, Bool>, owners:Map<String, String>):Map<String, Bool> {
		var modules:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var module = owners.get(name) ?? FrontendCompilation.initializerModule(name, owners);
			if (module != null)
				modules.set(module, true);
		}
		return modules;
	}

	/**
	 * Whether `name`, a function `state` holds, is typed again before retention's question is answered: it is selected, or it is
	 * made with a body that is (a dispatch entry, a lambda), so that what it names is asked for while that body is typed.
	 */
	static function typedAgainIn(state:ModuleState, selected:Map<String, Bool>, name:String):Bool {
		if (selected.exists(name))
			return true;
		var target = compiler.types.typing.calls.DefaultArguments.dispatchTarget(name);
		if (target != null)
			return typedAgainIn(state, selected, target);
		var fn = state.units.typed(name);
		return fn != null && fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda && fn.origin != null
			&& typedAgainIn(state, selected, fn.origin);
	}

	/** Body-only semantic reuse keeps every previous declaration, so it is valid only for an identical declaration set. */
	static function sameDeclarations(previous:AstProgram, current:AstProgram):Bool {
		// Structural type signatures ignore field order and metadata, which the codec reads from the declaration.
		if (previous.aliases != current.aliases) {
			if (previous.aliases.length != current.aliases.length)
				return false;
			for (index in 0...current.aliases.length)
				if (previous.aliases[index] != current.aliases[index]
					&& !compiler.syntax.CanonicalDigest.sameAliases(previous.aliases[index], current.aliases[index],
					PositionsCount.Ignored))
					return false;
		}
		if (!sameNamedDecls(previous.enums, current.enums, decl -> decl.name))
			return false;
		if (previous.abstracts != current.abstracts) {
			if (!sameNamedDecls(previous.abstracts, current.abstracts, decl -> decl.name))
				return false;
			var sameValuesOrder = previous.abstracts.length == current.abstracts.length;
			if (sameValuesOrder)
				for (i in 0...current.abstracts.length)
					if (previous.abstracts[i].name != current.abstracts[i].name
						|| (previous.abstracts[i].values != null) != (current.abstracts[i].values != null)) {
						sameValuesOrder = false;
						break;
					}
			if (!sameValuesOrder
				&& !sameNames([for (decl in previous.abstracts) if (decl.values != null) decl.name],
				[for (decl in current.abstracts) if (decl.values != null) decl.name]))
				return false;
		}
		return sameNamedDecls(previous.interfaces, current.interfaces, decl -> decl.name)
			&& sameNamedDecls(previous.classes, current.classes, decl -> decl.name)
			&& sameNamedDecls(previous.functions, current.functions, decl -> decl.name);
	}

	static function sameNamedDecls<T>(previous:Array<T>, current:Array<T>, nameOf:T->String):Bool {
		if (previous == current)
			return true;
		if (previous.length != current.length)
			return false;
		var inOrder = true;
		for (index in 0...current.length)
			if (nameOf(previous[index]) != nameOf(current[index])) {
				inOrder = false;
				break;
			}
		if (inOrder)
			return true;
		var known = [for (decl in previous) nameOf(decl) => true];
		for (decl in current)
			if (!known.exists(nameOf(decl)))
				return false;
		return true;
	}

	static function sameNames(previous:Array<String>, current:Array<String>):Bool {
		if (previous.length != current.length)
			return false;
		var known = [for (name in previous) name => true];
		for (name in current)
			if (!known.exists(name))
				return false;
		return true;
	}

	/**
	 * Every module typing called into without the source naming it was in the graph before anything was typed (`RuntimeType`
	 * declares them; `seedRuntimeModules` and `ModuleAnalyzer.addTypeDependencies` add them). A module missing here is a typer
	 * rule whose module `RuntimeType` does not declare: fail, naming it, and compile nothing typed without it.
	 */
	static function checkTypedRuntimeDependencies(context:CompilationContext, dependencies:Array<{
		var functionName:String;
		var target:String;
	}>, names:Array<String>):Void {
		var program = [for (name in names) name => true];
		for (dependency in dependencies) {
			if (!compiler.runtime.RuntimeType.isTypedDependency(dependency.target))
				throw new InternalError('Typing made "${dependency.functionName}" call "${dependency.target}", which RuntimeType does not declare, so the graph does not add it');
			// Only targets without native dynamic objects (Wasm) call the stdlib's class; elsewhere the dependency is unused.
			if (dependency.target == StdlibNames.DYNAMIC_OBJECT && !context.isWasmTarget())
				continue;
			var module = context.moduleAnalyzer.loadSourceModuleDependency(dependency.target);
			if (module == null || !program.exists(module))
				throw new InternalError('Module "${dependency.target}", which typing made "${dependency.functionName}" call, is not in the program');
		}
	}

	static function indexTypedInitializers(context:CompilationContext, typed:TypedProgram,
			reindexedModules:Map<String, Bool>):Void {
		var models = modelsByClass(context, reindexedModules);
		for (classDecl in typed.classes) {
			var owning = models.get(classDecl.name);
			if (owning != null)
				for (model in owning)
					for (field in classDecl.fields)
						if (field.initializer != null)
							model.index.indexTypedInitializer(classDecl.name + "." + field.name, field.type,
								field.initializer,
								context.state.semanticWorkspace.resolveSymbolId,
								context.state.semanticWorkspace.resolveEnumCaseId);
		}
	}

	/** The semantic models of `modules`, by the qualified name of each class they declare: looked up per class, not searched. */
	static function modelsByClass(context:CompilationContext,
			modules:Map<String, Bool>):Map<String, Array<compiler.semantic.SemanticModel>> {
		var result:Map<String, Array<compiler.semantic.SemanticModel>> = [];
		for (module in modules.keys()) {
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model == null)
				continue;
			for (classDecl in model.program.classes) {
				var name = ModuleCanonicalizer.typePath(module, model.program.packageName, classDecl.name,
					classDecl.visibility),
					owning = result.get(name);
				if (owning == null)
					result.set(name, [model]);
				else if (owning.indexOf(model) < 0)
					owning.push(model);
			}
		}
		return result;
	}

	static inline function now():Float
		return Sys.time() * 1000.0;

	static inline function checkCancelled(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();
}
