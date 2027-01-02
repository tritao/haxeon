package compiler.ir.pipeline;

import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrProgramIndex;
import compiler.ir.passes.objects.IrTypedDispatch.IrTypedInterfaceCalls;
import compiler.ir.passes.enums.IrEnumTagLowering.IrEnumTagLoweringPass;
import compiler.ir.passes.enums.IrEnumTagLowering.IrTagEscapesPass;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.ir.passes.IrTargetLowering;
import compiler.ir.passes.objects.IrClassTypeTests;
import compiler.ir.passes.objects.IrCheckedDynamicCasts;
import compiler.ir.passes.enums.IrClosedEnumTagAbi;
import compiler.ir.passes.cleanup.IrConstantBranches;
import compiler.ir.passes.cleanup.IrUninstantiatedTypeNulls;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.IrFunction;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.enums.IrInlineEnumLowering;
import compiler.ir.passes.enums.IrInlineEnumPayloads;
import compiler.ir.passes.IrInliner;
import compiler.ir.gen.IrMethodReferences;
import compiler.ir.passes.nullability.IrNullableClosureAbi;
import compiler.ir.passes.nullability.IrNullableScalarFields;
import compiler.ir.passes.nullability.IrNullableScalarFields.IrNullableScalarFieldsPass;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.nullability.IrNullableScalarFlow.NullableScalarResults;
import compiler.ir.IrObjectTable;
import compiler.ir.passes.nullability.IrOptionalFieldPlaces;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;
import compiler.ir.passes.objects.IrOverrideBridges;
import compiler.ir.IrProviders;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability.IrReachabilityReport;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.scalars.IrScalarClosures;
import compiler.ir.passes.scalars.IrValueScalarReplacement;
import compiler.ir.passes.nullability.IrStaticNullChecks;
import compiler.ir.passes.nullability.IrUncheckedNulls;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.objects.IrClassIds;
import compiler.ir.passes.objects.IrInterfaceDispatch;
import compiler.ir.passes.objects.IrInterfaceDispatch.IrInterfaceCalls;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.ir.passes.values.IrValueConstructorJoins;
import compiler.ir.passes.values.IrValueDynamicDispatch;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.IrVerifier;
import compiler.ir.IrVerifyStage;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.passes.objects.IrOwnedRecordFlattening;
import compiler.ir.passes.objects.IrOwnedRecordSummary;
import compiler.ir.passes.objects.IrReflectableTypes;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.core.InternalError;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.pipeline.IrStage.IrAssemblyStage;
import compiler.ir.pipeline.IrStage.IrAssemblyStageList;
import compiler.ir.pipeline.IrStage.IrStageList;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;

/**
 * The order of the whole-program IR passes, for every target, in one place.
 *
 * A build runs two lists. `assembly` runs inside `IrProgramAssembler.assemble`, from the generated functions and the declaration
 * tables to the finished program. The frontend then records its positional and live metadata on that program
 * (`FrontendCompilation.run`) and runs `target`, which ends with the inliner and the frontend verifier. The backend session then
 * builds the artifact from that program (`BackendSession`).
 *
 * Target differences are which stages a target enables (the predicates below, read from `IrPipelineContext`); each stage wraps an
 * existing pass as it is. The Wasm backend's own passes before its module builder are its stage lists (`WasmBackend.logical`,
 * `WasmBackend.erased`); the rest, which hand decisions to the module builders, run in each reference model's target layer
 * (`WasmLinearTargetIr`, `WasmGcTargetIr`) before the builder emits the module.
 *
 * To add a pass: write it as a function of the program (and the context, for what it reads besides the program), wrap it in a stage
 * at its place in the list, with `when` for the targets that run it, `inRelease` when it only makes the program smaller or faster
 * at the cost of a whole-program decision or another version of every function, and `checksPrune` when the early prune's check mode
 * must hold after it.
 */
class IrPipeline {
	/** From the generated functions to the finished program (`IrProgramAssembler.assemble`). */
	public static final assembly:IrAssemblyStageList = new IrAssemblyStageList("assembly", [
		new IrAssemblyStage("encode-bodies", encodeBodies).keepsPlaces(),
		// Before every other pass: generated IR is the same for every target, and the passes read what this target makes of it.
		IrFunctionStages.stage(IrTargetLowering.STAGE, targetLowering),
		IrFunctionStages.stage("constant-branches", constantBranches),
		// On the generated program, where every body is still its own function's.
		IrFunctionStages.stage(IrUncheckedNulls.STAGE, uncheckedNulls, uncheckedDeclarations).when(hasUncheckedBodies),
		// Erased dispatch can reach a specialized body that the original callers do not name.
		// Expose those targets before the walk filters typed enum/value conversions.
		new IrAssemblyStage("generic-owner-erasure", genericOwnerErasure)
			.withChanges(genericOwnerErasureWithChanges)
			.keepsPlaces(),
		new IrAssemblyStage("dispatch-walk", dispatchWalk).withChanges(dispatchWalkWithChanges)
			.when(walking)
			.keepsPlaces(),
		new IrAssemblyStage("enum-dynamic-dispatch-input", enumDynamicDispatchInput).keepsPlaces().readsFunctions(),
		IrFunctionStages.stage(IrEnumDynamicDispatch.STAGE, enumDynamicDispatch),
		new IrAssemblyStage("reachability-report", reachabilityReport).when(reportsReachability).keepsPlaces()
			.readsFunctions(),
		IrFunctionStages.stage(IrValueDynamicDispatch.STAGE, valueDynamicDispatch),
		IrFunctionStages.stage("override-bridges", overrideBridges, bridgedObjects),
		IrFunctionStages.stage(IrUninstantiatedTypeNulls.STAGE, uninstantiatedTypeNulls).when(walking).inRelease(),
		new IrAssemblyStage("entry-prune", entryPrune).withChanges(entryPruneWithChanges).when(pruning).prunes(),
		IrFunctionStages.stage("value-interface-boxes", valueInterfaceBoxes,
			addBoxObjects).fusesAcrossDone().checksPrune(),
		IrFunctionStages.stage("typed-interface-calls", typedInterfaceCalls),
		new IrAssemblyStage("typed-interface-dispatch",
			typedInterfaceDispatch).withChanges(typedInterfaceDispatchWithChanges).selfSettled(),
		new IrAssemblyStage("class-ids", classIds).keepsPlaces().readsFunctions(),
		IrFunctionStages.stage("interface-calls", interfaceCalls),
		new IrAssemblyStage("interface-dispatch", interfaceDispatch).withChanges(interfaceDispatchWithChanges)
			.selfSettled(),
		IrFunctionStages.stage(IrStructureAccess.STAGE, structureAccess),
		IrFunctionStages.stage("checked-dynamic-casts", checkedDynamicCasts).checksPrune(),
		IrFunctionStages.stage(IrClassTypeTests.STAGE, classTypeTests, classIdNative).when(numbersClasses)
			.inRelease(),
		IrFunctionStages.stage("exported-functions", exportedFunctions).when(exportsFunctions),
		new IrAssemblyStage("enum-specializations", enumSpecializations)
			.withChanges(enumSpecializationsWithChanges)
			.when(lowersEnums)
			.keepsPlaces(),
		IrFunctionStages.stage(IrEnumTagLoweringPass.STAGE, enumTagLowering, loweredEnumInput).when(lowersEnums),
		new IrAssemblyStage("inline-enum-lowering", inlineEnums).withChanges(inlineEnumsWithChanges)
			.when(lowersEnums)
			.memoized()
			.checksPrune(),
		IrFunctionStages.stage("optional-scalar-flow", optionalScalarFlow,
			optionalScalarObjects).checksPrune(),
		IrFunctionStages.stage(IrStaticNullChecks.STAGE, staticNullChecks).checksPrune(),
		new IrAssemblyStage("reflectable-objects", reflectableObjects).keepsPlaces().readsFunctions(),
		new IrAssemblyStage(IrObjectReflection.STAGE, objectReflection).keepsPlaces().readsFunctions(),
		// It rewrites the reflection helpers, which the object reflection added from `generatedStart` on.
		new IrAssemblyStage("reflection-casts", reflectionCasts).keepsPlaces(generatedStart).readsFunctions(),
		// Resolve logical optional-field place operations right before optional-field storage replaces fields with slots.
		IrFunctionStages.stage(IrOptionalFieldPlaces.STAGE, optionalFieldPlaces).when(hasOptionalFields),
		IrFunctionStages.stage(IrOptionalFieldStorage.STAGE, optionalFieldStorage,
			physicalFields).when(hasOptionalFields),
		IrFunctionStages.stage("nullable-scalar-fields", nullFields).checksPrune(REFLECTION),
		new IrAssemblyStage("runtime-surface", runtimeSurface).withChanges(runtimeSurfaceWithChanges).memoized(),
		IrFunctionStages.stage("enum-tag-escapes", assemblyEnumTagEscapes, escapedProgram)
	]);

	/**
	 * From the assembled program to the program the backends lower (`FrontendCompilation.run`). A release HashLink build runs
	 * every stage but the Wasm ones; a development or live one runs those that are not `inRelease`, and a development one the
	 * last cleanups on its `@:noGc` functions alone, so that a function is an island in both or in neither. Wasm32 and Wasm GC run the Wasm
	 * stages in place of the HashLink ones and verify in their module builders.
	 */
	public static final target:IrStageList = new IrStageList("target", [
		IrFunctionStages.programStage("closed-enum-tag-abi", closedEnumTagAbi,
			closedEnumTagProgram).inRelease(),
		new IrStage("value-array-rewrite", valueArrayRewrite).withChanges(valueArrayRewriteWithChanges),
		IrFunctionStages.programStage("inline-enum-payloads", inlineEnumPayloads,
			inlineEnumPayloadsProgram).when(inlinesEnumPayloads).inRelease(),
		IrFunctionStages.programStage(IrValueConstructorJoins.STAGE, valueConstructorJoins),
		IrFunctionStages.programStage(IrNullableClosureAbi.STAGE, nullableClosureAbi).when(usesScalarArguments),
		IrFunctionStages.programStage("scalar-arguments", scalarArguments).when(usesScalarArguments),
		IrFunctionStages.programStage("scalar-closures", scalarClosures).when(usesScalarClosures),
		new IrStage("scalar-replacement-objects", scalarReplacementObjects).keepsPlaces().readsFunctions(),
		IrFunctionStages.programStage(IrValueScalarReplacement.STAGE, valueScalarReplacement),
		IrFunctionStages.programStage("nullable-scalar-flow", nullableScalarFlow),
		IrFunctionStages.programStage(compiler.ir.passes.cleanup.IrPreInlineFinalize.STAGE,
			compiler.ir.passes.cleanup.IrPreInlineFinalize.stage),
		new IrStage("inliner", inliner).withChanges(inlinerWithChanges),
		new IrStage("post-inline-prune", postInlinePrune).withChanges(postInlinePruneWithChanges).memoized()
			.when(pruningPlainProgram),
		IrFunctionStages.programStage(IrOwnedRecordFlattening.STAGE, ownedRecordFlattening,
			ownedRecordFlatteningProgram).inRelease(),
		IrFunctionStages.programStage(compiler.ir.passes.scalars.IrFreshArgumentClones.STAGE,
			compiler.ir.passes.scalars.IrFreshArgumentClones.stage).inRelease(),
		IrFunctionStages.programStage(compiler.ir.passes.cleanup.IrPostInlineCleanup.STAGE,
			compiler.ir.passes.cleanup.IrPostInlineCleanup.stage).inRelease(),
		new IrStage("post-inline-int-ranges", postInlineIntRanges)
			.withChanges(postInlineIntRangesWithChanges).inRelease(),
		// The two stages above decide whether an allocation is left, so a development build runs them on what is audited.
		IrFunctionStages.programStage(compiler.ir.passes.scalars.IrFreshArgumentClones.NO_GC_STAGE,
			compiler.ir.passes.scalars.IrFreshArgumentClones.noGcStage).when(cleansNoGcAlone),
		IrFunctionStages.programStage(compiler.ir.passes.cleanup.IrPostInlineCleanup.NO_GC_STAGE,
			compiler.ir.passes.cleanup.IrPostInlineCleanup.noGcStage).when(cleansNoGcAlone),
		// Nothing after it makes or removes an allocation: what it finds left in a `@:noGc` function is an error.
		IrFunctionStages.programStage(compiler.ir.analysis.IrNoGcAudit.STAGE,
			compiler.ir.analysis.IrNoGcAudit.stage).when(compiler.ir.analysis.IrNoGcAudit.auditsHere),
		new IrStage("opportunity-census", opportunityCensus).when(reportsCensus).keepsPlaces().readsFunctions(),
		IrFunctionStages.programStage(compiler.ir.IrVerifyStage.IrVerifyAnswers.SPACE,
			verifier).when(verifiesHere),
		new IrStage("verifier-check", verifierCheck).when(checksVerification).keepsPlaces().readsFunctions()
	]);

	/** The enums each function names, read at the enum specializations (`IrEnumRuntimeSpecializations.mentionsAt`). */
	@:processWide("a step's declaration, only ever read")
	static final ENUM_MENTIONS = IrEnumRuntimeSpecializations.mentionsAt("enum-specializations");

	/**
	 * Everything the session's memos hold (`IrStageMemos`), each declared by the step that keeps it: the session registers it all
	 * when it starts. A function, not a static: each declaration is a static of its step's class.
	 */
	public static function memoDeclarations():compiler.ir.reuse.IrMemoDeclarations {
		var stages = [for (stage in assembly.stages) if (stage.memoizes) stage.name];
		for (stage in target.stages)
			if (stage.memoizes && stages.indexOf(stage.name) < 0)
				stages.push(stage.name);
		// The stages that run a pass with memos from within another stage: the value array rewrite.
		for (name in VALUE_ARRAY_STAGES)
			if (stages.indexOf(name) < 0)
				stages.push(name);
		var steps:Array<compiler.ir.reuse.IrStepKey.IrStepDeclaration> = [
			IrEntryPrune.DISPATCH_WALK,
			IrEntryPrune.PRUNE_WALK,
			IrEnumTagLoweringPass.CALLED_EQUALITIES,
			IrEnumDynamicDispatch.OBSERVED,
			IrEnumDynamicDispatch.DROPPED,
			compiler.ir.passes.enums.IrInlineEnumEligibility.REFLECTED,
			compiler.ir.passes.enums.IrInlineEnumEligibility.ESCAPES,
			compiler.ir.passes.enums.IrInlineEnumEligibility.STEP,
			compiler.ir.passes.enums.IrInlineEnumPayloads.REACH,
			compiler.ir.passes.enums.IrInlineEnumPayloads.CHOICE,
			IrClosedEnumTagAbi.REACH,
			IrClosedEnumTagAbi.CHOICE,
			IrInliner.COMPONENTS,
			IrNullableClosureAbi.CHOICE,
			IrNullableScalarFlow.CHOICE,
			compiler.ir.passes.nullability.IrOptionalScalarFlow.CHOICE,
			IrScalarArguments.CHOICE,
			IrScalarClosures.CHOICE,
			IrOwnedRecordFlattening.CHOICE,
			IrRuntimeSurface.NEEDS_STEP,
			compiler.ir.analysis.IrFunctionEffects.SOLVED
		];
		for (walk in compiler.ir.passes.cleanup.IrWholeProgramNullFold.WALKS)
			steps.push(walk);
		steps.push(compiler.ir.passes.cleanup.IrWholeProgramNullFold.PRUNE_WALK);
		return new compiler.ir.reuse.IrMemoDeclarations([
			compiler.abi.PositionalName.PRINTS,
			IrClassTypeTests.PLANS,
			IrEntryPrune.STUBS,
			IrEntryPrune.DISPATCH_LIVENESS,
			IrEntryPrune.PRUNE_LIVENESS,
			compiler.ir.passes.objects.IrInterfaceDispatch.PLANS,
			compiler.ir.analysis.IrEnumEscapeReach.CLOSURES,
			compiler.ir.analysis.IrInitializationCalls.CALLS,
			compiler.ir.analysis.IrInitializationCalls.STORES,
			IrClosedEnumTagAbi.ESCAPES,
			IrEnumDynamicDispatch.BOXES_OF,
			compiler.ir.passes.enums.IrInlineEnumEligibility.USES,
			compiler.ir.passes.enums.IrInlineEnumPayloads.ESCAPES,
			IrInliner.CALL_EDGES,
			IrNullableClosureAbi.USES,
			IrScalarArguments.CLOSURE_NAMES,
			IrScalarClosures.USES,
			compiler.ir.passes.scalars.IrFreshArgumentClones.READS,
			IrOwnedRecordSummary.SUMMARIES,
			IrProgramAssembler.RUNTIME_NEEDS,
			IrEntryPrune.INITIALIZER_SUMMARY,
			compiler.ir.analysis.IrFunctionEffects.BODIES,
			compiler.ir.passes.cleanup.IrWholeProgramNullFold.DISPATCH_EDGES
		], steps, [
			IrUninstantiatedTypeNulls.CREATIONS,
			ENUM_MENTIONS,
			IrProgramAssembler.RUNTIME_MENTIONS,
			IrGenericOwnerErasure.REQUESTS,
			IrMethodReferences.REQUESTS,
			compiler.ir.passes.objects.IrTypedDispatch.AT_LOWERING.requests,
			compiler.ir.passes.objects.IrTypedDispatch.AT_DISPATCH.requests,
			compiler.ir.passes.objects.IrInterfaceDispatch.CALL_REQUESTS,
			compiler.ir.passes.arrays.IrValueArrayProgramRewrite.ARRAY_TYPES
		], stages, IrFunctionStages.sharedStages(), IrInlineEnumLayout.configurations());
	}

	@:processWide("a declaration, only ever read")
	static final VALUE_ARRAY_STAGES = [
		compiler.ir.passes.arrays.IrArrayFactory.IrArrayFactoryPass.STAGE,
		compiler.ir.passes.arrays.IrValueArrayScalarLowering.STAGE,
		compiler.ir.passes.arrays.IrValueArrayProgramRewrite.STAGE
	];

	/** The names the prune check of a stage reports when it covers more than the stage. */
	static inline final REFLECTION = "object-reflection and nullable-scalar-fields";

	// Predicates.

	static function walking(assembly:IrAssembly, context:IrPipelineContext):Bool
		return context.walkFromEntry;

	static function pruning(assembly:IrAssembly, context:IrPipelineContext):Bool
		return context.pruneFromEntry;

	/** Asked twice a build, and a fact of the objects alone: a session keeps the answer while they are the same ones. */
	static function hasOptionalFields(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var objects = assembly.objects, memos = context.stageMemos;
		if (memos == null)
			return IrOptionalFieldStorage.hasPlans(objects);
		var cache = memos.optionalPlansCache.get();
		if (cache != null && cache.objects.length == objects.length) {
			var index = 0;
			while (index < objects.length && cache.objects[index] == objects[index])
				index++;
			if (index == objects.length) {
				if (memos.checks && IrOptionalFieldStorage.hasPlans(objects) != cache.result)
					throw new InternalError("--check-reuse: the objects' optional field plans changed with no object");
				return cache.result;
			}
		}
		var result = IrOptionalFieldStorage.hasPlans(objects);
		memos.optionalPlansCache.set({objects: objects.copy(), result: result});
		return result;
	}

	static function reportsReachability(assembly:IrAssembly, context:IrPipelineContext):Bool
		return IrReachabilityReport.enabled();

	static function exportsFunctions(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var exported = context.exportedFunctions;
		return exported != null && exported.length > 0;
	}

	/** Interface calls go through the class id dispatch entries on HashLink; the Wasm targets still dispatch at each call. */
	static function lowersEnums(assembly:IrAssembly, context:IrPipelineContext):Bool
		return context.laneTarget != null;

	static function pruningPlainProgram(program:IrProgram, context:IrPipelineContext):Bool
		return context.pruneFromEntry && !context.livePatching && (context.isRelease() || !context.isWasm());

	static function inlinesEnumPayloads(program:IrProgram, context:IrPipelineContext):Bool
		return IrInlineEnumPayloads.hasCandidates(program);

	static function wasm(program:IrProgram, context:IrPipelineContext):Bool
		return context.isWasm();

	static function usesScalarArguments(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm()
			|| context.laneTarget == IrValueLaneTarget.Wasm32
			|| context.laneTarget == IrValueLaneTarget.WasmGc;

	static function usesScalarClosures(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm();

	static function verifiesHere(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm() && context.options.verifyIr;

	static function checksVerification(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm() && context.options.checkReuse;

	/** Whether only the `@:noGc` functions take the release's last cleanup: a build that is audited and is no release. */
	static function cleansNoGcAlone(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isRelease() && compiler.ir.analysis.IrNoGcAudit.audits(program, context);

	static function reportsCensus(program:IrProgram, context:IrPipelineContext):Bool
		return context.options.irCensus;

	// Assembly stages.

	static function hasUncheckedBodies(assembly:IrAssembly, context:IrPipelineContext):Bool
		return IrUncheckedNulls.applies(assembly.functions);

	static function uncheckedNulls(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrUncheckedNulls(assembly.objects, assembly.staticFields, context.passScratch.bodyBuilder);

	static function uncheckedDeclarations(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var unchecked = cast(pass, IrUncheckedNulls),
			objects = unchecked.updatedObjects,
			staticFields = unchecked.updatedStaticFields;
		if (objects != null)
			assembly.objects = objects;
		if (staticFields != null)
			assembly.staticFields = staticFields;
	}

	/** What the target makes of generated IR (ADR 0003 layer 6); with `--verify-ir`, each function's IR is checked target-free first. */
	static function targetLowering(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrTargetLowering(context.profile, IrProgramIndex.ofAssembly(assembly), context.options.verifyIr);

	/** Before anything walks the program, so a branch that cannot be taken links nothing it calls. */
	static function constantBranches(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrConstantBranches(context.passScratch);

	static function uninstantiatedTypeNulls(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var memos = context.stageMemos;
		return new IrUninstantiatedTypeNulls(context.passScratch,
			assembly.dispatchWalk == null ? null : assembly.dispatchWalk.reached, IrProgramIndex.ofAssembly(assembly),
			memos == null ? null : memos.database,
			memos == null ? null : IrUninstantiatedTypeNulls.CREATIONS.of(memos),
			memos == null ? null : memos.createdTypes, memos);
	}

	/** What the prune walks: the program as it stands, with `functions`. */
	static function pruneInputOf(assembly:IrAssembly, context:IrPipelineContext,
			functions:Array<IrFunction>):IrProgram {
		var entryPoint = context.entryPoint;
		var input = new IrProgram(entryPoint == null ? "main" : entryPoint);
		input.objects = assembly.objects;
		input.interfaces = assembly.interfaces;
		input.enums = assembly.enums;
		input.staticFields = assembly.staticFields;
		input.functions = functions;
		input.natives = assembly.natives;
		input.cNatives = assembly.cNatives;
		IrProgramIndex.of(input).adopt(assembly.index);
		return input;
	}

	/** Whether the native with `symbol` finds a class's methods by name, or makes an instance of a class it is given. */
	static function reflectsMethods(symbol:String):Bool
		return switch symbol {
			case "__reflect_field", "__reflect_object_field", "__reflect_has_field", "__reflect_field_name",
				"__reflect_object_field_name", "__reflect_field_count", "__reflect_object_field_count",
				"__type_class_create", "__type_class_create_empty": true;
			default: false;
		};

	/**
	 * What a plain build's prune keeps (docs/design/REACHABILITY_WALK.md): the roots are the entry function, the initializers `__init` runs and
	 * the exported functions; the reflection helpers are generated after the walk, so what they will call is reached through these
	 * dependencies.
	 */
	static function pruneDependencies(assembly:IrAssembly):compiler.ir.analysis.IrTypeAwareWalk.IrClassDependencies {
		var facts = assembly.generator.facts, observableBits = facts.observableFieldBitsById;
		// A session's walk keeps this function across builds: it holds nothing of the build but what `inputs` says.
		function dependencies(index:IrProgramIndex, object:IrObject, symbols:Array<String>,
				hasFunction:(String) -> Bool):Array<IrSymbol> {
			var result = [
				for (name in IrObjectReflection.dependencies(IrObjectTable.ofIndex(index), observableBits, object,
					symbols,
					hasFunction))
					IrSymbol.of(name)
			];
			if (symbols.contains("__std_string")) {
				var method = index.findMethodSymbol(object.name, "toString");
				if (method != null)
					result.push(method);
			}
			if (symbols.any(reflectsMethods))
				for (method in object.methods)
					result.push(method.functionName);
			return result;
		}
		var symbols = IrObjectReflection.helperSymbols().concat([
			"__std_string",
			"__type_class_create",
			"__type_class_create_empty"
		]);
		return {
			inputs: facts.observableBitsInput("observable-bits "),
			symbols: symbols,
			of: dependencies
		};
	}

	/**
	 * A build that is not live decides whether it reflects over object layouts from the natives reached code calls, so a module that
	 * is loaded but unused (`runtime.DynamicAccess`, which every program with a stdlib has) changes nothing. A pruned build also decides the Dynamic
	 * dispatch of enums and structs from what is reached: an enum or struct that no reached code can have, and a helper that only
	 * unreached code asked for, change nothing (the dispatches rewrite every `__dynamic_equal` site once any type registers). A build
	 * that keeps what it does not reach (Wasm, whose builders emit only what they reach) rewrites every function.
	 */
	static function dispatchWalk(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return dispatchWalkWithChanges(assembly, context, null);

	static function dispatchWalkWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		var functions = assembly.functions;
		var walkRun = changes == null ? null : changes.outputRun(functions.length);
		var walk = IrEntryPrune.walk(pruneInputOf(assembly, context, functions), context.pruneRoots,
			IrEntryPrune.DISPATCH_WALK, pruneDependencies(assembly), context.stageMemos, walkRun);
		assembly.dispatchWalk = walk;
		assembly.reachedNatives = walk.calledNatives;
		if (context.pruneFromEntry) {
			var memos = context.stageMemos;
			// The functions' liveness is what the stages after the walk read of it: a walk that ran again and reached the same
			// functions changes none, so the unreached set stays last build's object.
			var liveness = memos == null ? null : memos.liveness(IrEntryPrune.DISPATCH_LIVENESS);
			if (liveness != null)
				liveness.publish(functions, walk);
			var walkCache = memos != null ? memos.dispatchWalkCache.active(memos.checks) : null;
			var reusedUnreached:Null<Map<String, Bool>> = null;
			if (walkCache != null && liveness != null) {
				if (walkCache.liveness == liveness.changedIn && walkCache.keys.length == functions.length) {
					var ok = true, keys = walkCache.keys;
					for (i in 0...functions.length)
						if (functions[i].symbol.functionKey() != keys[i]) {
							ok = false;
							break;
						}
					if (ok)
						reusedUnreached = walkCache.unreached;
				} else if (walkCache.walked == walk
					&& (functions.length == walkCache.keys.length + 1 || walkCache.keys.length == functions.length + 1))
					{
					var keys = walkCache.keys,
						curLen = functions.length,
						prevLen = keys.length,
						prefixLen = 0,
						minLen = curLen < prevLen ? curLen : prevLen;
					while (prefixLen < minLen && functions[prefixLen].symbol.functionKey() == keys[prefixLen])
						prefixLen++;
					var suffixLen = 0, maxSuffix = minLen - prefixLen;
					while (suffixLen < maxSuffix
						&& functions[curLen - 1 - suffixLen].symbol.functionKey() == keys[prevLen - 1 - suffixLen])
						suffixLen++;
					var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
					if (midCur == 1 && midPrev == 0) {
						var added = functions[prefixLen];
						var nextUnreached = walkCache.unreached.copy();
						if (!walk.reached.exists(added.symbol.symbolId()))
							nextUnreached.set(added.name, true);
						if (memos != null)
							memos.dispatchWalkCache.changeInPlace();
						keys.insert(prefixLen, added.symbol.functionKey());
						walkCache.unreached = nextUnreached;
						walkCache.liveness = liveness.changedIn;
						reusedUnreached = nextUnreached;
					} else if (midCur == 0 && midPrev == 1) {
						var removedKey = keys[prefixLen],
							removedSym = compiler.ir.IrSymbol.ofFunctionKey(removedKey);
						if (removedSym != null) {
							var nextUnreached = walkCache.unreached.copy();
							nextUnreached.remove(removedSym.name);
							if (memos != null)
								memos.dispatchWalkCache.changeInPlace();
							keys.splice(prefixLen, 1);
							walkCache.unreached = nextUnreached;
							walkCache.liveness = liveness.changedIn;
							reusedUnreached = nextUnreached;
						}
					}
				}
			}
			if (walkCache != null && reusedUnreached != null) {
				if (walkCache.walked != walk) {
					if (memos != null)
						memos.dispatchWalkCache.changeInPlace();
					walkCache.walked = walk;
				}
				assembly.unreached = reusedUnreached;
			} else {
				var unreached = [for (fn in functions) if (!walk.reached.exists(fn.symbol.symbolId())) fn.name => true];
				assembly.unreached = unreached;
				if (memos != null && liveness != null && !memos.checks)
					memos.dispatchWalkCache.set({
						walked: walk,
						liveness: liveness.changedIn,
						keys: compiler.ir.pipeline.IrFunctionStages
							.copyWithHeadroom([for (fn in functions) fn.symbol.functionKey()]),
						unreached: unreached
					});
			}
		}
		return assembly;
	}

	static function enumDynamicDispatchInput(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var entryPoint = context.entryPoint,
			objects = assembly.objects,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			natives = assembly.natives,
			cNatives = assembly.cNatives,
			functions = assembly.functions,
			walk = assembly.dispatchWalk,
			memos = context.stageMemos;
		var reflectionInput = new IrProgram(entryPoint == null ? "main" : entryPoint);
		reflectionInput.objects = objects;
		reflectionInput.interfaces = interfaces;
		reflectionInput.enums = enums;
		reflectionInput.staticFields = staticFields;
		reflectionInput.functions = functions;
		reflectionInput.natives = natives;
		reflectionInput.cNatives = cNatives;
		// The reflection decisions of the enum dispatch read what reached code does, not what every loaded module declares.
		reflectionInput.reachedNatives = assembly.reachedNatives;
		if (walk != null && context.pruneFromEntry) {
			var cache = memos != null ? memos.enumDynamicDispatchInputCache.active(memos.checks) : null,
				liveness = memos == null ? 0 : memos.liveness(IrEntryPrune.DISPATCH_LIVENESS).changedIn;
			if (cache != null && memos != null
				&& cache.pruneFromEntry
				&& cache.entryPoint == entryPoint
				&& IrDeclarationEquality.sameSymbolSet(cache.reachedNatives, assembly.reachedNatives)
				&& IrDeclarationEquality.sameObjects(cache.objectsIn, objects)
				&& IrDeclarationEquality.sameInterfaces(cache.interfacesIn, interfaces)
				&& IrDeclarationEquality.sameEnums(cache.enumsIn, enums)
				&& IrDeclarationEquality.sameStaticFields(cache.staticsIn, staticFields)
				&& IrDeclarationEquality.sameNatives(cache.nativesIn, natives)
				&& IrDeclarationEquality.sameCNatives(cache.cNativesIn, cNatives)) {
				var prevFns = cache.functionsIn,
					curLen = functions.length,
					prevLen = prevFns.length;
				if (cache.liveness == liveness && curLen == prevLen) {
					var ok = true, dirty:Null<Array<Int>> = null;
					for (i in 0...curLen) {
						var fn = functions[i], prev = prevFns[i];
						if (fn != prev) {
							if (fn.symbol.functionKey() != prev.symbol.functionKey()) {
								ok = false;
								break;
							}
							if (dirty == null)
								dirty = [];
							dirty.push(i);
						}
					}
					if (ok) {
						memos.enumDynamicDispatchInputCache.changeInPlace();
						var outFunctions = cache.functionsOut;
						if (dirty != null) {
							var patched:Null<Array<IrFunction>> = null;
							for (idx in dirty) {
								var fn = functions[idx];
								prevFns[idx] = fn;
								var outPos = cache.reachedPosOfIndex[idx];
								if (outPos >= 0) {
									if (patched == null)
										patched = outFunctions.copy();
									patched[outPos] = fn;
								}
							}
							if (patched != null) {
								outFunctions = patched;
								cache.functionsOut = patched;
							}
						}
						reflectionInput.functions = outFunctions;
						reflectionInput.natives = cache.nativesOut;
						reflectionInput.cNatives = cache.cNativesOut;
						assembly.reflectionInput = reflectionInput;
						return assembly;
					}
				} else if (curLen == prevLen + 1 || prevLen == curLen + 1) {
					var dispatchCache = memos.dispatchWalkCache.get();
					if (dispatchCache != null && dispatchCache.walked == walk) {
						var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
						while (prefixLen < minLen
							&& functions[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
							prefixLen++;
						var suffixLen = 0, maxSuffix = minLen - prefixLen;
						while (suffixLen < maxSuffix
							&& functions[curLen - 1 - suffixLen].symbol.functionKey()
							== prevFns[prevLen - 1 - suffixLen]
							.symbol.functionKey())
							suffixLen++;
						var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
						var canSplice = (midCur == 1 && midPrev == 0
							&& !walk.reached.exists(functions[prefixLen].symbol.symbolId()))
							|| (midCur == 0 && midPrev == 1 && cache.reachedPosOfIndex[prefixLen] < 0);
						if (canSplice) {
							memos.enumDynamicDispatchInputCache.changeInPlace();
							if (midCur == 1) {
								prevFns.insert(prefixLen, functions[prefixLen]);
								cache.reachedPosOfIndex.insert(prefixLen, -1);
							} else {
								prevFns.splice(prefixLen, 1);
								cache.reachedPosOfIndex.splice(prefixLen, 1);
							}
							var outFunctions = cache.functionsOut, patched:Null<Array<IrFunction>> = null;
							for (i in 0...curLen) {
								var fn = functions[i];
								if (prevFns[i] != fn) {
									prevFns[i] = fn;
									var outPos = cache.reachedPosOfIndex[i];
									if (outPos >= 0) {
										if (patched == null)
											patched = outFunctions.copy();
										patched[outPos] = fn;
									}
								}
							}
							if (patched != null) {
								outFunctions = patched;
								cache.functionsOut = patched;
							}
							cache.liveness = liveness;
							reflectionInput.functions = outFunctions;
							reflectionInput.natives = cache.nativesOut;
							reflectionInput.cNatives = cache.cNativesOut;
							assembly.reflectionInput = reflectionInput;
							return assembly;
						}
					}
				}
			}
			var reachedPosOfIndex:Array<Int> = [];
			reachedPosOfIndex.reserve(functions.length + 16);
			reachedPosOfIndex.resize(functions.length);
			var filteredFunctions:Array<IrFunction> = [];
			for (i in 0...functions.length) {
				var fn = functions[i];
				if (walk.reached.exists(fn.symbol.symbolId())) {
					reachedPosOfIndex[i] = filteredFunctions.length;
					filteredFunctions.push(fn);
				} else {
					reachedPosOfIndex[i] = -1;
				}
			}
			var filteredNatives = [
				for (native in natives)
					if (walk.calledNatives.exists(compiler.core.Symbol.SymbolTable.intern(native.name))) native
			],
				filteredCNatives = [
					for (native in cNatives)
						if (walk.calledNatives.exists(compiler.core.Symbol.SymbolTable.intern(native.name))) native
				];
			reflectionInput.functions = filteredFunctions;
			reflectionInput.natives = filteredNatives;
			reflectionInput.cNatives = filteredCNatives;
			if (memos != null && !memos.checks)
				memos.enumDynamicDispatchInputCache.set({
					liveness: liveness,
					pruneFromEntry: true,
					entryPoint: entryPoint,
					objectsIn: objects.copy(),
					interfacesIn: interfaces.copy(),
					enumsIn: enums.copy(),
					staticsIn: staticFields.copy(),
					nativesIn: natives.copy(),
					cNativesIn: cNatives.copy(),
					reachedNatives: assembly.reachedNatives == null ? null : assembly.reachedNatives.copy(),
					functionsIn: IrFunctionStages.copyWithHeadroom(functions),
					reachedPosOfIndex: reachedPosOfIndex,
					functionsOut: filteredFunctions,
					nativesOut: filteredNatives,
					cNativesOut: filteredCNatives
				});
		}
		assembly.reflectionInput = reflectionInput;
		return assembly;
	}

	static function enumDynamicDispatch(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrEnumDynamicDispatch(assembly.reflectionInput, assembly.reflectableObjects, assembly.unreached,
			context.stageMemos, context.passScratch.bodyBuilder);

	static function reachabilityReport(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var reflectionInput = assembly.reflectionInput;
		if (reflectionInput == null)
			throw new InternalError("The reachability report needs the enum dispatch input");
		reflectionInput.functions = assembly.functions;
		IrReachabilityReport.report("after enum dispatch (the 3a prune point)", reflectionInput);
		return assembly;
	}

	static function valueDynamicDispatch(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		// `reflectionInput` is only read by `enum-dynamic-dispatch` and `reachability-report`; release it before the
		// remaining assembly stages so it does not pin a pre-enum-dispatch copy of the IR.
		assembly.reflectionInput = null;
		var walk = assembly.dispatchWalk;
		// The created set holds whenever the build walked from its entry, as for the interface boxes (IrProgram.createdClasses).
		return new IrValueDynamicDispatch(IrProgramIndex.ofAssembly(assembly), assembly.unreached,
			walk == null ? null : walk.createdClasses, context.passScratch.bodyBuilder, null,
			context.stageMemos, assembly.reachedNatives);
	}

	static function genericOwnerErasure(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return genericOwnerErasureWithChanges(assembly, context, null);

	static function genericOwnerErasureWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		// Method values first: a bound method of an erased generic owner calls an erased operation, which erasure then makes.
		var memos = context.stageMemos,
			functions = assembly.functions,
			facts = assembly.generator.facts,
			objects = assembly.objects,
			cache = memos != null ? memos.genericOwnerErasureCache.active(memos.checks) : null;
		var received = changes == null ? 0 : changes.producer;
		if (cache != null && memos != null && changes != null
			&& changes.unchangedForCache(compiler.ir.pipeline.IrFunctionStages.IrChangeImpact.GENERIC_OWNERS,
			cache.received, cache.functionsIn.length, functions.length)
			&& ProgramFacts.sameGenericOwnerOrigins(cache.facts, facts)) {
			memos.genericOwnerErasureCache.changeInPlace();
			changes.overlayDirty(functions, cache.functionsIn);
			cache.received = received;
			var db = memos.database;
			if (cache.derivedSlots.length > 0) {
				var derivedKind = memos.sharedStage("ir-derived", true).functions;
				for (slot in cache.derivedSlots)
					derivedKind.hold(db, slot);
			}
			memos.stageFacts.markStageLive(db, IrMethodReferences.STAGE + ":helpers");
			memos.stageFacts.markStageLive(db, IrGenericOwnerErasure.STAGE + ":helpers");
			for (fn in cache.generated)
				functions.push(fn);
			return assembly;
		}
		if (cache != null && memos != null
			&& ProgramFacts.sameGenericOwnerOrigins(cache.facts, facts)
			&& compiler.ir.reuse.IrWalkTables.sameObjectList(cache.objects, objects)) {
			var prevFns = cache.functionsIn,
				curLen = functions.length,
				prevLen = prevFns.length,
				ok = false;
			if (curLen == prevLen) {
				ok = true;
				var dirty:Null<Array<Int>> = null;
				for (i in 0...curLen) {
					var fn = functions[i], prev = prevFns[i];
					if (fn == prev)
						continue;
					if (fn.symbol.functionKey() != prev.symbol.functionKey()
						|| !compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)
						|| !IrGenericOwnerErasure.sameFunctionRequests(fn, prev)) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
				if (ok) {
					memos.genericOwnerErasureCache.changeInPlace();
					if (dirty != null)
						for (i in dirty)
							prevFns[i] = functions[i];
				}
			} else if (curLen > prevLen ? curLen - prevLen <= 32 : prevLen - curLen <= 32) {
				var prefixLen = 0, minLen = curLen < prevLen ? curLen : prevLen;
				while (prefixLen < minLen
					&& functions[prefixLen].symbol.functionKey() == prevFns[prefixLen].symbol.functionKey())
					prefixLen++;
				var suffixLen = 0, maxSuffix = minLen - prefixLen;
				while (suffixLen < maxSuffix
					&& functions[curLen - 1 - suffixLen].symbol.functionKey() == prevFns[prevLen - 1 - suffixLen]
					.symbol.functionKey())
					suffixLen++;
				var midCur = curLen - prefixLen - suffixLen, midPrev = prevLen - prefixLen - suffixLen;
				if (midCur <= 32 && midPrev <= 32) {
					ok = true;
					inline function samePair(i:Int, old:Int):Bool {
						var fn = functions[i], prev = prevFns[old];
						return fn == prev
							|| (compiler.ir.reuse.IrWalkTables.sameDeclaration(fn, prev)
							&& IrGenericOwnerErasure.sameFunctionRequests(fn, prev));
					}
					for (i in 0...prefixLen)
						if (!samePair(i, i)) {
							ok = false;
							break;
						}
					var shift = prevLen - curLen;
					if (ok)
						for (i in (curLen - suffixLen)...curLen)
							if (!samePair(i, i + shift)) {
								ok = false;
								break;
							}
					if (ok) {
						var midPrevByKey = new Map<Int, Int>(), matchedPrev = new Map<Int, Bool>();
						for (old in prefixLen...prefixLen + midPrev)
							midPrevByKey.set(prevFns[old].symbol.functionKey(), old);
						for (i in prefixLen...prefixLen + midCur) {
							var fn = functions[i], old = midPrevByKey.get(fn.symbol.functionKey());
							if (old != null) {
								matchedPrev.set(old, true);
								if (!samePair(i, old)) {
									ok = false;
									break;
								}
							} else if (!IrGenericOwnerErasure.hasNoRequests(fn)) {
								ok = false;
								break;
							}
						}
						if (ok)
							for (old in prefixLen...prefixLen + midPrev)
								if (!matchedPrev.exists(old) && !IrGenericOwnerErasure.hasNoRequests(prevFns[old])) {
									ok = false;
									break;
								}
					}
					if (ok) {
						memos.genericOwnerErasureCache.changeInPlace();
						if (midCur == 1 && midPrev == 0) {
							prevFns.insert(prefixLen, functions[prefixLen]);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i])
									prevFns[i] = functions[i];
						} else if (midCur == 0 && midPrev == 1) {
							prevFns.splice(prefixLen, 1);
							for (i in 0...curLen)
								if (prevFns[i] != functions[i])
									prevFns[i] = functions[i];
						} else
							cache.functionsIn = functions.copy();
					}
				}
			}
			if (ok) {
				cache.received = received;
				var db = memos.database;
				if (cache.derivedSlots.length > 0) {
					var derivedKind = memos.sharedStage("ir-derived", true).functions;
					for (slot in cache.derivedSlots)
						derivedKind.hold(db, slot);
				}
				memos.stageFacts.markStageLive(db, IrMethodReferences.STAGE + ":helpers");
				memos.stageFacts.markStageLive(db, IrGenericOwnerErasure.STAGE + ":helpers");
				for (fn in cache.generated)
					functions.push(fn);
				return assembly;
			}
		}
		var cacheInput = memos != null && !memos.checks ? IrFunctionStages.copyWithHeadroom(functions) : null,
			beforeMethodRef = functions.length,
			declarations = IrProgramIndex.ofAssembly(assembly);
		IrMethodReferences.generate(functions, declarations, memos,
			derivedHelpers(IrMethodReferences.STAGE, context));
		var afterMethodRef = functions.length;
		IrGenericOwnerErasure.generate(facts, functions, declarations, memos,
			derivedHelpers(IrGenericOwnerErasure.STAGE, context));
		if (cacheInput != null && memos != null && !memos.checks) {
			var generated = functions.slice(beforeMethodRef),
				derivedSlots:Array<Int> = [];
			if (generated.length > 0) {
				var derivedQueries = memos.sharedStage("ir-derived", true),
					derivedKind = derivedQueries.functions;
				for (i in beforeMethodRef...afterMethodRef) {
					var slot = derivedKind.slotOf(derivedQueries.sharedKey(IrMethodReferences.STAGE,
						functions[i].symbol.functionKey()));
					if (slot >= 0)
						derivedSlots.push(slot);
				}
				for (i in afterMethodRef...functions.length) {
					var slot = derivedKind.slotOf(derivedQueries.sharedKey(IrGenericOwnerErasure.STAGE,
						functions[i].symbol.functionKey()));
					if (slot >= 0)
						derivedSlots.push(slot);
				}
			}
			memos.genericOwnerErasureCache.set({
				received: received,
				facts: facts,
				objects: objects.copy(),
				functionsIn: cacheInput,
				generated: generated,
				derivedSlots: derivedSlots
			});
		}
		return assembly;
	}

	/** Every method slot keeps its topmost declaration's signature; overrides that lower to another get a bridge in the slot. */
	static function overrideBridges(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrOverrideBridges(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder,
			context.stageMemos);

	static function bridgedObjects(assembly:IrAssembly, pass:IrFunctionPass):Void
		assembly.objects = cast(pass, IrOverrideBridges).objects;

	/**
	 * The prune point (docs/design/REACHABILITY_WALK.md): after the enum providers and generic owner erasure, which settle the class names and the
	 * helpers, and before every later pass. The entry function is created last, so the roots are what it calls: main, and the
	 * initializers `__init` runs. With `--check-reuse`, after each later stage that checks the prune nothing may call a function it
	 * removed (the failure of 2026-11-10).
	 */
	static function entryPrune(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return entryPruneWithChanges(assembly, context, null);

	static function entryPruneWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		var functions = assembly.functions;
		var pruneInput = pruneInputOf(assembly, context, functions);
		var pruned = IrEntryPrune.run(pruneInput, context.pruneRoots,
			[for (fn in context.staticInitializers) fn.name], pruneDependencies(assembly),
			context.stageMemos, context.declaredMethods, changes);
		context.pruned = pruned.removed;
		context.stubbed = pruned.stubbed;
		context.uninitialized = pruned.uninitialized;
		if (pruned.unreachedBodies != null)
			context.unreachedBodies = pruned.unreachedBodies;
		context.prunedMethods = pruned.removedMethods;
		assembly.reachedNatives = pruned.calledNatives;
		assembly.functions = pruneInput.functions;
		assembly.objects = pruneInput.objects;
		IrProgramIndex.ofAssembly(assembly).adopt(pruneInput.index);
		return assembly;
	}

	static function valueInterfaceBoxes(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var walk = assembly.dispatchWalk;
		// The walk's created set holds whether or not the build prunes: a Wasm build walks without pruning, and demand typing
		// leaves an uncreated struct's methods untyped either way.
		return new IrValueInterfaceBoxes(IrProgramIndex.ofAssembly(assembly), null,
			derivedHelpers(IrValueInterfaceBoxes.STAGE, context), walk == null ? null : walk.createdClasses);
	}

	/** The box objects the value interface boxes made join the program's objects. */
	static function addBoxObjects(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var made = cast(pass, IrValueInterfaceBoxes).made;
		if (made.length > 0) {
			var objects = assembly.objects.copy();
			assembly.objects = objects;
			for (box in made) {
				objects.push(box);
				assembly.interfaceBoxes.set(box.name, true);
			}
		}
	}

	static function typedInterfaceCalls(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrTypedInterfaceCalls(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder);

	/**
	 * The typed dispatchers the calls ask for, each with an entry per implementing object, generated with their value
	 * conversions boxed (`IrValueInterfaceBoxes`), as the program's own functions were before them.
	 */
	static function typedInterfaceDispatch(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return typedInterfaceDispatchWithChanges(assembly, context, null);

	/** The dispatchers it sets among the functions are told as changes (`IrStageChanges.overlaid`), the boxes after them compared. */
	static function typedInterfaceDispatchWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		var functions = assembly.functions,
			start = functions.length,
			declarations = IrProgramIndex.ofAssembly(assembly),
			walk = assembly.dispatchWalk,
			retainsObjects = context.livePatching
				&& context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm,
			created = walk == null || retainsObjects ? null : walk.createdClasses;
		IrTypedDispatch.generate(functions, declarations, IrTypedDispatch.AT_DISPATCH, context.stageMemos,
			context.passScratch.bodyBuilder, created, created == null ? null : assembly.interfaceBoxes, changes);
		if (functions.length > start) {
			var existing = functions.slice(0, start);
			assembly.functions = existing.concat(IrValueInterfaceBoxes.rewriteDerived("typed-interface-boxes",
				functions.slice(start), declarations, existing, context.stageMemos, context.passScratch.bodyBuilder,
				walk == null ? null : walk.createdClasses, made -> {
					var objects = assembly.objects.copy();
					for (box in made) {
						objects.push(box);
						assembly.interfaceBoxes.set(box.name, true);
					}
					assembly.objects = objects;
				}));
		}
		return assembly;
	}

	/**
	 * The ids of the classes that can have an instance (`IrClassIds`): in a build that walks from its entry the classes reached code
	 * creates (`IrTypeAwareWalk`), numbered in preorder of the class tree, so a loaded but unused module's class takes no id and moves
	 * none, a class's subclasses follow it, and a warm build numbers them as a fresh one. A live HashLink session, whose reloads are
	 * handed objects earlier builds made, and a build that does not walk give every class an id from the session's ids, so an id is
	 * never a class's by the program alone (`IrClassIdState.ofProgram`). The interface boxes the reached conversions made after the
	 * walk (`IrAssembly.interfaceBoxes`) are created too. Only the dispatch entries generated next read the ids, so a class a later pass
	 * adds needs none.
	 */
	static function classIds(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var objects = assembly.objects,
			walk = assembly.dispatchWalk,
			retainsObjects = context.livePatching
				&& context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm,
			memos = context.stageMemos;
		var cache = memos != null ? memos.classIdsCache.active(memos.checks) : null;
		var activeWalk = walk == null || retainsObjects ? null : walk;
		if (cache != null && cache.state == context.classIds && cache.retainsObjects == retainsObjects
			&& (cache.objectsIn == objects
			|| compiler.ir.reuse.IrWalkTables.sameObjectListBesideMethods(cache.objectsIn, objects))
			&& cache.walk == activeWalk
			&& (activeWalk == null || IrDeclarationEquality.sameNameSet(cache.interfaceBoxes, assembly.interfaceBoxes)))
			return assembly;
		var next = if (activeWalk == null) IrClassIds.assignClasses(context.classIds, objects) else {
			var created = activeWalk.createdClasses;
			IrClassIds.numberClasses(context.classIds, objects,
				name -> created.exists(name) || assembly.interfaceBoxes.exists(name));
		};
		context.classIds = next;
		if (memos != null && !memos.checks)
			memos.classIdsCache.set({
				objectsIn: objects,
				retainsObjects: retainsObjects,
				walk: activeWalk,
				interfaceBoxes: activeWalk == null ? [] : assembly.interfaceBoxes.copy(),
				state: next
			});
		return assembly;
	}

	static function interfaceCalls(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrInterfaceCalls(IrProgramIndex.ofAssembly(assembly), !foreignObjects(context),
			context.passScratch.bodyBuilder);

	/**
	 * Whether a dispatch entry may be handed another load's objects: only a live HashLink session can (a reload keeps those a host
	 * retained). A Wasm patch keeps every live type's id (`WasmTypeIdPlan.compatibleWith`), and a build that is not live loads nothing
	 * else, so its objects are always its own.
	 */
	static function foreignObjects(context:IrPipelineContext):Bool
		return context.livePatching && context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm;

	/** The dispatch entries the interface calls name, from the classes and the ids the `class-ids` stage gave them. */
	static function interfaceDispatch(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return interfaceDispatchWithChanges(assembly, context, null);

	/** The entries it sets among the functions are told as changes (`IrStageChanges.overlaid`). */
	static function interfaceDispatchWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		var classIds = context.classIds;
		if (classIds == null)
			throw new InternalError("Interface dispatch needs the class ids");
		var functions = assembly.functions,
			foreign = foreignObjects(context);
		IrInterfaceDispatch.generate(functions, IrProgramIndex.ofAssembly(assembly), classIds, foreign,
			!context.livePatching,
			context.stageMemos, context.passScratch.bodyBuilder, changes);
		var natives = assembly.natives;
		if (foreign
			&& !natives.any(native -> native.name == IrInterfaceDispatch.METHOD)
			&& functions.any(fn -> IrInterfaceDispatch.isEntry(fn.name)))
			natives.push(IrInterfaceDispatch.METHOD_NATIVE);
		if (foreign && IrInterfaceDispatch.hasVariableEntry(functions))
			for (native in [IrInterfaceDispatch.FIELD_NATIVE, IrInterfaceDispatch.SET_FIELD_NATIVE])
				if (!natives.any(declared -> declared.name == native.name))
					natives.push(native);
		return assembly;
	}

	/**
	 * Whether a class id type test (`IrClassTypeTests`) can answer for every object the program meets: its ids are the program's. No
	 * object of another load, whose ids an earlier build gave, reaches a release build, the only one with these tests.
	 */
	static function numbersClasses(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var classIds = context.classIds;
		return classIds != null && classIds.ofProgram && classIds.subtrees != null;
	}

	static function classTypeTests(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var classIds = context.classIds;
		if (classIds == null)
			throw new InternalError("Class type tests need the class ids");
		var memos = context.stageMemos;
		return new IrClassTypeTests(IrProgramIndex.ofAssembly(assembly), classIds, memos,
			context.passScratch.bodyBuilder);
	}

	/**
	 * The structure accesses to fields whose type a later stage rewrites, expanded while types are logical; the readers and
	 * writers of all, so their checked casts are lowered with the rest.
	 */
	static function structureAccess(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrStructureAccess(assembly.objects, context.passScratch, context.stageMemos, false,
			context.profile);

	/** Declares the class id read the type test helpers call, when some were made. */
	static function classIdNative(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var natives = assembly.natives;
		if ((cast pass:IrClassTypeTests).madeHelpers()
			&& !natives.any(native -> native.name == IrClassTypeTests.CLASS_ID))
			natives.push(IrClassTypeTests.CLASS_ID_NATIVE);
	}

	/** HashLink checks object casts itself, but interface casts need checks on every target. */
	static function checkedDynamicCasts(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrCheckedDynamicCasts(IrProgramIndex.ofAssembly(assembly),
			context.profile.nativeReflectionDispatch,
			null,
			false,
			false, IrCheckedDynamicCasts.STAGE, context.stageMemos,
			context.passScratch.bodyBuilder);

	static function exportedFunctions(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrExportedFunctions(context.exportedFunctions ?? []);

	/** Choose source enum storage before optional-flow and reflection helpers choose their ABI. */
	static function enumSpecializations(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return enumSpecializationsWithChanges(assembly, context, null);

	static function enumSpecializationsWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		if (context.canonicalObjects == null)
			throw new InternalError("Inline enum lowering requires canonical objects");
		var entryPoint = context.entryPoint;
		var enumInput = new IrProgram(entryPoint == null ? "main" : entryPoint);
		enumInput.functions = assembly.functions;
		enumInput.reachedNatives = assembly.reachedNatives;
		enumInput.objects = assembly.objects;
		enumInput.interfaces = assembly.interfaces;
		enumInput.staticFields = assembly.staticFields;
		enumInput.natives = assembly.natives;
		enumInput.cNatives = assembly.cNatives;
		var summaryRun = changes == null ? null : changes.outputRun(assembly.functions.length);
		enumInput.enums = IrEnumRuntimeSpecializations.materialize(assembly.enums, assembly.functions,
			enumInput.objects, enumInput.staticFields, enumInput.natives, enumInput.interfaces, enumInput.cNatives,
			ENUM_MENTIONS, context.stageMemos, summaryRun);
		IrProgramIndex.of(enumInput).adopt(assembly.index);
		assembly.enumInput = enumInput;
		return assembly;
	}

	static function enumTagLowering(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var enumInput = assembly.enumInput;
		if (enumInput == null)
			throw new InternalError("Enum tag lowering needs the enum specializations' input");
		return new IrEnumTagLoweringPass(enumInput, context.stageMemos, context.passScratch.bodyBuilder);
	}

	/** The enum input is the program the tag lowering finished: its tables and, from here, its functions. */
	static function loweredEnumInput(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var enumInput = assembly.enumInput;
		if (enumInput != null)
			enumInput.functions = assembly.functions;
	}

	static function inlineEnums(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return inlineEnumsWithChanges(assembly, context, null);

	/** Its per-function run takes and tells the changes; what it sets and appends after that run is told too. */
	static function inlineEnumsWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		var enumInput = assembly.enumInput, canonicalObjects = context.canonicalObjects;
		if (enumInput == null || canonicalObjects == null)
			throw new InternalError("Inline enum lowering needs the enum specializations' input");
		var walk = assembly.dispatchWalk,
			retainsObjects = context.livePatching
				&& context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm,
			created = walk == null || retainsObjects ? null : walk.createdClasses;
		var enumOutput = IrInlineEnumLowering.run(enumInput, context.lanes(), canonicalObjects,
			assembly.reflectableObjects, context.passScratch.bodyBuilder, context.stageMemos, context.passScratch,
			created, created == null ? null : assembly.interfaceBoxes, changes);
		assembly.functions = enumOutput.functions;
		assembly.objects = enumOutput.objects;
		assembly.interfaces = enumOutput.interfaces;
		assembly.staticFields = enumOutput.staticFields;
		assembly.natives = enumOutput.natives;
		assembly.enums = enumOutput.enums;
		IrProgramIndex.ofAssembly(assembly).adopt(enumOutput.index);
		return assembly;
	}

	static function optionalScalarFlow(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var entryPoint = context.entryPoint;
		var view = new IrProgram(entryPoint == null ? "main" : entryPoint);
		view.objects = assembly.objects;
		view.interfaces = assembly.interfaces;
		view.enums = assembly.enums;
		view.staticFields = assembly.staticFields;
		view.natives = assembly.natives;
		view.cNatives = assembly.cNatives;
		return new IrOptionalScalarFlow(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder,
			context.stageMemos, view);
	}

	static function optionalScalarObjects(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var updated = cast(pass, IrOptionalScalarFlow).updatedDeclarations;
		if (updated != null)
			assembly.objects = updated;
	}

	static function staticNullChecks(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrStaticNullChecks(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder,
			context.stageMemos);

	/**
	 * Value objects, interface boxes and anonymous records are reflectable too, besides the classes the typed program lists; not
	 * an inline enum's values or a nullable scalar result's pairs, which no program sees as values.
	 */
	static function reflectableObjects(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var memos = context.stageMemos,
			reflectableIn = assembly.reflectableObjects,
			objects = assembly.objects,
			cache = memos != null ? memos.reflectableCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& IrDeclarationEquality.sameStringArrays(cache.reflectableIn, reflectableIn)
			&& compiler.ir.reuse.IrWalkTables.sameObjectListBesideMethods(cache.objectsIn, objects)) {
			assembly.reflectableObjects = cache.result;
			return assembly;
		}
		var reflectable = reflectableIn.copy();
		var known:Map<String, Bool> = [for (name in reflectable) name => true];
		for (object in objects)
			if ((object.isValue
				|| object.boxedValue != null
				|| compiler.semantic.SemanticSignature.isAnonymousName(object.name))
				&& object.inlineEnum == null
				&& object.nullableResult == null
				&& !known.exists(object.name)) {
				reflectable.push(object.name);
				known.set(object.name, true);
			}
		if (memos != null && !memos.checks)
			memos.reflectableCache.set({
				reflectableIn: reflectableIn.copy(),
				objectsIn: objects.copy(),
				result: reflectable
			});
		assembly.reflectableObjects = reflectable;
		return assembly;
	}

	static function objectReflection(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var functions = assembly.functions,
			generator = assembly.generator,
			natives = assembly.natives,
			cNatives = assembly.cNatives,
			objects = assembly.objects,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			walk = assembly.dispatchWalk,
			retainsObjects = context.livePatching
				&& context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm,
			created = walk == null || retainsObjects ? null : walk.createdClasses,
			reflectable = created == null ? assembly.reflectableObjects : [
				for (name in assembly.reflectableObjects)
					if (created.exists(name) || assembly.interfaceBoxes.exists(name)) name
			],
			entryPoint = context.entryPoint ?? "main",
			classIds = numbersClasses(assembly, context) ? context.classIds : null,
			memos = context.stageMemos,
			cache = memos != null ? memos.objectReflectionCache.active(memos.checks) : null;
		if (cache != null && memos != null
			&& ProgramFacts.sameObservableFieldBits(cache.facts, generator.facts)
			&& cache.profile == context.profile.key()
			&& cache.classIds == classIds
			&& cache.entryPoint == entryPoint
			&& IrDeclarationEquality.sameNatives(cache.nativesIn, natives)
			&& cache.cNativesIn.length == cNatives.length
			&& cache.interfacesIn.length == interfaces.length
			&& cache.enumsIn.length == enums.length
			&& IrDeclarationEquality.sameObjects(cache.objectsIn, objects)
			&& IrDeclarationEquality.sameStringArrays(cache.reflectableIn, reflectable)
			&& IrDeclarationEquality.sameSymbolSet(cache.reachedIn, assembly.reachedNatives)
			&& cache.functionsIn.length == functions.length) {
			var ok = true, dirty:Null<Array<Int>> = null;
			for (i in 0...functions.length) {
				var fn = functions[i], prev = cache.functionsIn[i];
				if (fn != prev) {
					if (fn.symbol.functionKey() != prev.symbol.functionKey()
						|| (cache.sensitiveMethodNames.exists(fn.symbol.symbolId())
						&& !compiler.ir.reuse.IrWalkTables.sameSignature(fn, prev))
						|| !IrReflectableTypes.sameFunctionContribution(prev, fn, entryPoint)) {
						ok = false;
						break;
					}
					if (dirty == null)
						dirty = [];
					dirty.push(i);
				}
			}
			if (ok) {
				var db = memos.database;
				if (cache.derivedSlots.length > 0) {
					var derivedKind = memos.sharedStage("ir-derived", true).functions;
					for (slot in cache.derivedSlots)
						derivedKind.hold(db, slot);
				}
				memos.stageFacts.markStageLive(db, IrObjectReflection.STAGE + ":helpers");
				if (dirty != null) {
					memos.objectReflectionCache.changeInPlace();

					// The session's memo (`memos`) keeps them: frozen.
					var builder = context.passScratch.bodyBuilder;
					for (idx in dirty) {
						var fn = functions[idx];
						cache.functionsIn[idx] = fn;
						fn.freeze(builder);
					}
				}
				assembly.generatedStart = functions.length;
				assembly.natives = cache.nativesOut.copy();
				if (cache.generated.length > 0) {
					functions = memos.detachBorrowed(functions);
					assembly.functions = functions;
					for (fn in cache.generated)
						functions.push(fn);
				}
				return assembly;
			}
		}
		var start = functions.length,
			canCache = memos != null && !memos.checks,
			nativesIn = canCache ? natives.copy() : null,
			cNativesIn = canCache ? cNatives.copy() : null,
			objectsIn = canCache ? objects.copy() : null,
			interfacesIn = canCache ? interfaces.copy() : null,
			enumsIn = canCache ? enums.copy() : null,
			reflectableIn = canCache ? reflectable.copy() : null,
			functionsIn = canCache ? functions.copy() : null;
		var escapedReflectable = IrObjectReflection.usesReachedLayouts(natives, assembly.reachedNatives)
			? IrReflectableTypes.filter(objects, interfaces, enums, functions, natives, cNatives,
			entryPoint, reflectable, assembly.reachedNatives)
			: reflectable;
		if (memos != null) {
			functions = memos.detachBorrowed(functions);
			assembly.functions = functions;
		}
		assembly.generatedStart = start;
		assembly.natives = IrObjectReflection.generate(generator.facts, natives, objects,
			escapedReflectable, functions, context.profile, IrProgramIndex.ofAssembly(assembly),
			assembly.reachedNatives, context.options.checkReuse,
			derivedHelpers(IrObjectReflection.STAGE, context), classIds);
		freezeKept(functions, context);
		var nativesOut = assembly.natives;
		if (canCache && memos != null && nativesIn != null && cNativesIn != null && objectsIn != null
			&& interfacesIn != null && enumsIn != null && reflectableIn != null && functionsIn != null) {
			var sensitiveMethodNames = new compiler.core.Symbol.SymbolMap<Bool>();
			for (object in objectsIn)
				for (method in object.methods)
					if (!IrMethodReferences.isDynamicSlot(method.name))
						sensitiveMethodNames.set(method.functionName.symbolId(), true);
			var generated = functions.slice(start),
				derivedSlots:Array<Int> = [];
			if (generated.length > 0) {
				var derivedQueries = memos.sharedStage("ir-derived", true),
					derivedKind = derivedQueries.functions;
				for (fn in generated) {
					var slot = derivedKind.slotOf(derivedQueries.sharedKey(IrObjectReflection.STAGE,
						fn.symbol.functionKey()));
					if (slot >= 0)
						derivedSlots.push(slot);
				}
			}
			memos.objectReflectionCache.set({
				facts: generator.facts,
				observableBitsPrint: generator.facts.observableBitsInput(""),
				nativesIn: nativesIn,
				cNativesIn: cNativesIn,
				objectsIn: objectsIn,
				interfacesIn: interfacesIn,
				enumsIn: enumsIn,
				reflectableIn: reflectableIn,
				entryPoint: entryPoint,
				profile: context.profile.key(),
				classIds: classIds,
				reachedIn: assembly.reachedNatives == null ? null : assembly.reachedNatives.copy(),
				functionsIn: functionsIn,
				sensitiveMethodNames: sensitiveMethodNames,
				nativesOut: nativesOut.copy(),
				generated: generated,
				derivedSlots: derivedSlots
			});
		}
		return assembly;
	}

	/** What `stage` derives its helpers through (`IrDerivedHelpers`), in the session's memo when there is one. */
	static function derivedHelpers(stage:String, context:IrPipelineContext):IrDerivedHelpers
		return new IrDerivedHelpers(stage, context.stageMemos, context.passScratch.bodyBuilder);

	/** Freezes the bodies of `functions` in a session (`IrPipelineContext.stageMemos`), where the database keeps them. */
	static function freezeKept(functions:Array<IrFunction>, context:IrPipelineContext):Void {
		if (context.stageMemos == null)
			return;
		var builder = context.passScratch.bodyBuilder;
		for (fn in functions)
			fn.freeze(builder);
	}

	/** Where the object reflection's helpers start, which `reflection-casts` rewrites. */
	static function generatedStart(assembly:IrAssembly):Int
		return assembly.generatedStart;

	/**
	 * Reflection helpers are generated after the ordinary cast pass. Check their dynamic stores too, so a bad reflected value throws
	 * instead of trapping or corrupting a field.
	 */
	static function reflectionCasts(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var functions = assembly.functions, start = assembly.generatedStart;
		if (functions.length > start) {
			var existing = functions.slice(0, start);
			assembly.functions = existing.concat(IrCheckedDynamicCasts.rewriteBodies("reflection-casts",
				functions.slice(start), IrProgramIndex.ofAssembly(assembly),
				context.profile.nativeReflectionDispatch,
				existing,
				true,
				true, assembly.natives, context.passScratch.bodyBuilder, context.stageMemos));
		}
		return assembly;
	}

	static function optionalFieldPlaces(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrOptionalFieldPlaces(IrProgramIndex.ofAssembly(assembly));

	static function optionalFieldStorage(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrOptionalFieldStorage(assembly.objects, context.stageMemos, context.passScratch.bodyBuilder);

	/** The objects hold the optional fields' slots in place of the fields. */
	static function physicalFields(assembly:IrAssembly, pass:IrFunctionPass):Void
		assembly.objects = cast(pass, IrOptionalFieldStorage).physicalObjects(assembly.objects);

	/**
	 * In a session, the functions the assembly starts from are frozen, as the database keeps them and the stages edit copies; last
	 * build's object for a function nothing changed (`IrStageMemos.startBuild`) is frozen already.
	 */
	static function encodeBodies(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		freezeKept(assembly.functions, context);
		return assembly;
	}

	static function nullFields(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrNullableScalarFieldsPass(new IrNullableScalarFields(IrProgramIndex.ofAssembly(assembly)),
			context.passScratch.bodyBuilder);

	static function runtimeSurface(assembly:IrAssembly, context:IrPipelineContext):IrAssembly
		return runtimeSurfaceWithChanges(assembly, context, null);

	static function runtimeSurfaceWithChanges(assembly:IrAssembly, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrAssembly {
		var program = compiler.ir.pipeline.IrRuntimeSurface.finish(assembly, context, changes);
		assembly.program = program;
		// From here the stages work on the finished program's functions.
		assembly.functions = program.functions;
		return assembly;
	}

	static function assemblyEnumTagEscapes(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var program = assembly.program;
		if (program == null)
			throw new InternalError("The enum tag escapes run on the finished program");
		return new IrTagEscapesPass(program, context.passScratch.bodyBuilder, context.stageMemos,
			"assembly-enum-tag-escapes");
	}

	/** The finished program's functions are the stage's. */
	static function escapedProgram(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var program = assembly.program;
		if (program != null)
			program.functions = assembly.functions;
	}

	// Target stages.

	static function closedEnumTagAbi(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrClosedEnumTagAbi(program, context.reflectable, context.passScratch.bodyBuilder,
			context.stageMemos);

	/** The program with the closed tags projected in its tables too. */
	static function closedEnumTagProgram(program:IrProgram, pass:IrFunctionPass):IrProgram
		return cast(pass, IrClosedEnumTagAbi).result();

	static function valueArrayRewrite(program:IrProgram, context:IrPipelineContext):IrProgram
		return valueArrayRewriteWithChanges(program, context, null);

	static function valueArrayRewriteWithChanges(program:IrProgram, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrProgram {
		var laneTarget = context.lanes();
		IrValueArrayProgramRewrite.rewriteAll(program, laneTarget == IrValueLaneTarget.HashLink ? 64 : 32, laneTarget,
			context.passScratch, context.stageMemos, changes);
		return program;
	}

	static function inlineEnumPayloads(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrInlineEnumPayloads(program, context.reflectable, context.passScratch.bodyBuilder,
			context.stageMemos, context.laneTarget == IrValueLaneTarget.HashLink);

	static function inlineEnumPayloadsProgram(program:IrProgram, pass:IrFunctionPass):IrProgram
		return cast(pass, IrInlineEnumPayloads).result();

	/**
	 * Value constructors and accessors are expanded, and value joins are scalarized before `scalar-arguments`,
	 * before the scalar call ABI is chosen; its call rewrite can introduce further value joins, so
	 * `value-scalar-replacement` scalarizes value phis again before scalar replacement.
	 */
	static function valueConstructorJoins(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrValueConstructorJoins(program, context.passScratch, context.stageMemos,
			usesScalarArguments(program, context));

	static function nullableClosureAbi(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrNullableClosureAbi(program, context.passScratch, context.stageMemos);

	/** Target scalar argument ABI (Wasm keeps arguments-only with value lanes; HashLink/C also lowers result areas). */
	static function scalarArguments(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrScalarArguments(program, context.isWasm(), context.passScratch, context.stageMemos);

	static function scalarClosures(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrScalarClosures(program, context.passScratch, context.stageMemos);

	static function scalarReplacementObjects(program:IrProgram, context:IrPipelineContext):IrProgram {
		context.scalarObjects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		return program;
	}

	/** Fused value phi scalarization and scalar replacement of value objects. */
	static function valueScalarReplacement(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrValueScalarReplacement(program, context.scalarObjects, !context.isWasm(), context.passScratch,
			context.stageMemos);

	static function nullableScalarFlow(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrNullableScalarFlow(program, context.passScratch, context.stageMemos,
			context.options.checkReuse, context.isWasm() ? ValuePair : ResultArea);

	/** Runs also when only load/store forwarding is enabled: it compares and publishes the final IR. */
	static function inliner(program:IrProgram, context:IrPipelineContext):IrProgram
		return inlinerWithChanges(program, context, null);

	static function inlinerWithChanges(program:IrProgram, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrProgram {
		context.inlinerChanged = IrInliner.run(program, context.profile, context.options, context.instrumentScope,
			context.stageMemos, context.passScratch, changes);
		compiler.ir.inspect.IrAllocationReport.report(program, context.sources);
		var memos = context.stageMemos;
		// `--check-reuse`: what the session keeps for the next compile is frozen, so no stage of this one changed it in place.
		if (context.options.checkReuse && memos != null) {
			var unfrozen = memos.inliner().unfrozen();
			if (unfrozen != null)
				throw new InternalError('--check-reuse: the inliner keeps $unfrozen with a body that is not frozen');
		}
		return program;
	}

	static function ownedRecordFlattening(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrOwnedRecordFlattening(program, context.passScratch, context.stageMemos,
			next -> context.scalarObjects = IrObjectTable.ofIndex(IrProgramIndex.of(next)));

	static function ownedRecordFlatteningProgram(program:IrProgram, pass:IrFunctionPass):IrProgram
		return cast(pass, IrOwnedRecordFlattening).result();

	/**
	 * Drops functions that became unreachable after `IrInliner` inlined all of their call sites (such as optional-field,
	 * flags, value-constructor, and optional-scalar forwarding helpers), so `IrFreshArgumentClones`, `IrPostInlineCleanup`,
	 * and `IrVerifyStage` only process live functions.
	 */
	static function postInlinePrune(program:IrProgram, context:IrPipelineContext):IrProgram
		return postInlinePruneWithChanges(program, context, null);

	static function postInlinePruneWithChanges(program:IrProgram, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrProgram {
		var unjudged = compiler.ir.analysis.IrNoGcAudit.unjudged(program, context), roots = context.exportedFunctions;
		if (unjudged.kept.length > 0)
			roots = roots == null ? unjudged.kept : roots.concat(unjudged.kept);
		if (context.isRelease())
			compiler.ir.passes.cleanup.IrWholeProgramNullFold.run(program, roots,
				context.passScratch, context.stageMemos, changes, unjudged.failing);
		else
			compiler.ir.passes.cleanup.IrWholeProgramNullFold.pruneOnly(program, roots,
				context.stageMemos, changes);
		return program;
	}

	static function postInlineIntRanges(program:IrProgram, context:IrPipelineContext):IrProgram
		return postInlineIntRangesWithChanges(program, context, null);

	static function postInlineIntRangesWithChanges(program:IrProgram, context:IrPipelineContext,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):IrProgram {
		var memos = context.stageMemos;
		var since = memos != null ? IrFunction.versionsGiven() : 0;
		var rewrittenIndices:Array<Int> = [];
		var rewritten = compiler.ir.passes.cleanup.IrIntFieldRanges.run(program, context.passScratch, rewrittenIndices);
		if (memos != null) {
			if (rewritten > 0)
				memos.settle("post-inline-int-ranges", program.functions, since, context.passScratch.bodyBuilder);
			var prevRewritten = memos.intRangesRewritten;
			memos.intRangesRewritten = rewrittenIndices;
			if (changes != null && changes.previous != 0 && changes.current != null
				&& (rewrittenIndices.length > 0 || prevRewritten.length > 0)) {
				var dirty = changes.current;
				var seen = new Map<Int, Bool>();
				for (idx in dirty)
					seen.set(idx, true);
				var added = false;
				for (idx in rewrittenIndices)
					if (!seen.exists(idx)) {
						seen.set(idx, true);
						dirty.push(idx);
						added = true;
					}
				var prevPositions = changes.previousPositions;
				if (prevPositions == null) {
					for (idx in prevRewritten)
						if (idx < program.functions.length && !seen.exists(idx)) {
							seen.set(idx, true);
							dirty.push(idx);
							added = true;
						}
				} else {
					var prevSet = new Map<Int, Bool>();
					for (idx in prevRewritten)
						prevSet.set(idx, true);
					for (curIdx in 0...prevPositions.length) {
						var oldIdx = prevPositions[curIdx];
						if (oldIdx >= 0 && prevSet.exists(oldIdx) && !seen.exists(curIdx)) {
							seen.set(curIdx, true);
							dirty.push(curIdx);
							added = true;
						}
					}
				}
				if (added)
					dirty.sort((a, b) -> a - b);
			}
		}
		return program;
	}

	/**
	 * HashLink has its scalar closure ABI here. Wasm verifies after its target-specific closure escape adapters exist. In a session a
	 * function is verified again only when it or what it read of the program changed (`IrVerifyStage`).
	 */
	static function verifier(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var memos = context.stageMemos;
		return new IrVerifyStage(program, memos == null ? null : memos.verifyAnswers, context.options.checkIrBody,
			memos != null && memos.checks);
	}

	static function opportunityCensus(program:IrProgram, context:IrPipelineContext):IrProgram {
		compiler.ir.inspect.IrOpportunityCensus.report(program, context.options.inlining, context.options.irCensus);
		return program;
	}

	/** `--check-reuse`: the memoized verification accepted only what a full one accepts, and every provider call is declared. */
	static function verifierCheck(program:IrProgram, context:IrPipelineContext):IrProgram {
		try
			IrVerifier.verify(program)
		catch (error:InternalError)
			throw new InternalError('--check-reuse: verification skipped a function that fails in full: ${error.message}');
		var providerProblem = IrProviders.check(program.functions);
		if (providerProblem != null)
			throw new InternalError('--check-reuse: $providerProblem');
		return program;
	}
}
