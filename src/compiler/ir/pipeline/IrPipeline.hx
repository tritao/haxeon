package compiler.ir.pipeline;

import compiler.ir.model.IrProgramIndex;
import compiler.ir.passes.objects.IrTypedDispatch.IrTypedInterfaceCalls;
import compiler.ir.passes.enums.IrEnumTagLowering.IrEnumTagLoweringPass;
import compiler.ir.passes.enums.IrEnumTagLowering.IrTagEscapesPass;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.ir.passes.objects.IrClassTypeTests;
import compiler.ir.passes.objects.IrCheckedDynamicCasts;
import compiler.ir.passes.enums.IrClosedEnumTagAbi;
import compiler.ir.passes.cleanup.IrConstantBranches;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.model.IrFunction;
import compiler.ir.passes.enums.IrInlineEnumLayout;
import compiler.ir.passes.enums.IrInlineEnumLowering;
import compiler.ir.passes.enums.IrInlineEnumPayloads;
import compiler.ir.passes.inlining.IrInliner;
import compiler.ir.gen.IrMethodReferences;
import compiler.ir.passes.nullability.IrNullableScalarFields;
import compiler.ir.passes.nullability.IrNullableScalarFields.IrNullableScalarFieldsPass;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.nullability.IrNullableScalarFlow.NullableScalarResults;
import compiler.ir.model.IrObjectTable;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;
import compiler.ir.passes.objects.IrOverrideBridges;
import compiler.ir.model.IrProviders;
import compiler.ir.analysis.IrReachability.IrReachabilityReport;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.scalars.IrScalarClosures;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.ir.passes.nullability.IrStaticNullChecks;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.objects.IrClassIds;
import compiler.ir.passes.objects.IrInterfaceDispatch;
import compiler.ir.passes.objects.IrInterfaceDispatch.IrInterfaceCalls;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.ir.passes.values.IrValueConstructors;
import compiler.ir.passes.values.IrValueObjectRows;
import compiler.ir.model.IrOpcode;
import compiler.ir.passes.values.IrValueDynamicDispatch;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.passes.values.IrValuePhiScalarization;
import compiler.ir.verify.IrVerifier;
import compiler.ir.verify.IrVerifyStage;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.core.InternalError;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrProgram;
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
 * `WasmBackend.erased`); the module builders still run the rest interleaved with the module they build
 * (`WasmScalarClosureEscapes`, `WasmLinearModuleBuilder`, `WasmGcModuleBuilder`).
 *
 * To add a pass: write it as a function of the program (and the context, for what it reads besides the program), wrap it in a stage
 * at its place in the list, with `when` for the targets that run it and `checksPrune` when the early prune's check mode must hold after it.
 */
class IrPipeline {
	/** From the generated functions to the finished program (`IrProgramAssembler.assemble`). */
	public static final assembly:IrAssemblyStageList = new IrAssemblyStageList("assembly", [
		new IrAssemblyStage("encode-bodies", encodeBodies),
		IrFunctionStages.stage("constant-branches", constantBranches),
		// Erased dispatch can reach a specialized body that the original callers do not name.
		// Expose those targets before the walk filters typed enum/value conversions.
		new IrAssemblyStage("generic-owner-erasure", genericOwnerErasure).when(hasObjects),
		new IrAssemblyStage("dispatch-walk", dispatchWalk).when(walking),
		new IrAssemblyStage("enum-dynamic-dispatch-input", enumDynamicDispatchInput).when(hasObjects),
		IrFunctionStages.stage(IrEnumDynamicDispatch.STAGE, enumDynamicDispatch).when(hasObjects),
		new IrAssemblyStage("reachability-report", reachabilityReport).when(reportsReachability),
		IrFunctionStages.stage(IrValueDynamicDispatch.STAGE, valueDynamicDispatch).when(hasObjects),
		IrFunctionStages.stage("override-bridges", overrideBridges, bridgedObjects).when(hasObjects),
		new IrAssemblyStage("entry-prune", entryPrune).when(pruning).prunes(),
		IrFunctionStages.stage("value-interface-boxes", valueInterfaceBoxes,
			addBoxObjects).when(hasInterfaces).fusesAcrossDone().checksPrune(),
		IrFunctionStages.stage("typed-interface-calls", typedInterfaceCalls).when(hasInterfaces),
		new IrAssemblyStage("typed-interface-dispatch", typedInterfaceDispatch).when(hasInterfaces),
		new IrAssemblyStage("class-ids", classIds).when(hasObjects),
		IrFunctionStages.stage("interface-calls", interfaceCalls).when(hasObjects),
		new IrAssemblyStage("interface-dispatch", interfaceDispatch).when(hasObjects),
		IrFunctionStages.stage("checked-dynamic-casts", checkedDynamicCasts).when(hasObjects).checksPrune(),
		IrFunctionStages.stage(IrClassTypeTests.STAGE, classTypeTests, classIdNative).when(numbersClasses),
		IrFunctionStages.stage("exported-functions", exportedFunctions).when(exportsFunctions),
		new IrAssemblyStage("enum-specializations", enumSpecializations).when(lowersEnums),
		IrFunctionStages.stage(IrEnumTagLoweringPass.STAGE, enumTagLowering, loweredEnumInput).when(lowersEnums),
		new IrAssemblyStage("inline-enum-lowering", inlineEnums).when(lowersEnums).memoized().checksPrune(),
		IrFunctionStages.stage("optional-scalar-flow", optionalScalarFlow).when(hasObjects).checksPrune(),
		IrFunctionStages.stage(IrStaticNullChecks.STAGE, staticNullChecks).checksPrune(),
		new IrAssemblyStage("reflectable-objects", reflectableObjects).when(hasReflectable),
		new IrAssemblyStage(IrObjectReflection.STAGE, objectReflection),
		new IrAssemblyStage("reflection-casts", reflectionCasts).when(hasObjects),
		IrFunctionStages.stage(IrOptionalFieldStorage.STAGE, optionalFieldStorage,
			physicalFields).when(hasOptionalFields),
		IrFunctionStages.stage("nullable-scalar-fields", nullFields).when(hasObjects).checksPrune(REFLECTION),
		new IrAssemblyStage("runtime-surface", runtimeSurface),
		IrFunctionStages.stage("enum-tag-escapes", assemblyEnumTagEscapes, escapedProgram)
	]);

	/**
	 * From the assembled program to the program the backends lower (`FrontendCompilation.run`). A plain HashLink build runs every stage
	 * but the Wasm ones (`closed-enum-tag-abi` only in release mode); a live HashLink build also skips the closed tag ABI. Wasm32 and
	 * Wasm GC run the Wasm stages in place of the HashLink ones and verify in their module builders.
	 */
	public static final target:IrStageList = new IrStageList("target", [
		IrFunctionStages.programStage("closed-enum-tag-abi", closedEnumTagAbi,
			closedEnumTagProgram).when(closesEnumTags),
		new IrStage("value-array-rewrite", valueArrayRewrite),
		IrFunctionStages.programStage("inline-enum-payloads", inlineEnumPayloads,
			inlineEnumPayloadsProgram).when(inlinesEnumPayloads),
		IrFunctionStages.programStage("value-constructors", valueConstructors).when(wasmValueLanes),
		IrFunctionStages.programStage("scalar-argument-joins", valuePhiScalarizationBodies).when(wasmValueLanes),
		IrFunctionStages.programStage("scalar-arguments", scalarArgumentsOnly).when(wasmValueLanes),
		IrFunctionStages.programStage("value-phi-scalarization", valuePhiScalarizationBodies).when(wasmValueLanes),
		IrFunctionStages.programStage("value-constructors", valueConstructors).when(wasmWithoutLanes),
		IrFunctionStages.programStage("value-phi-scalarization", valuePhiScalarizationBodies).when(wasmWithoutLanes),
		IrFunctionStages.programStage("value-constructors", valueConstructors).when(hashLink),
		IrFunctionStages.programStage("scalar-argument-joins", valuePhiScalarizationBodies).when(hashLink),
		IrFunctionStages.programStage("scalar-arguments", scalarArguments).when(hashLink),
		IrFunctionStages.programStage("scalar-closures", scalarClosures).when(hashLink),
		new IrStage("scalar-replacement-objects", scalarReplacementObjects),
		IrFunctionStages.programStage("value-phi-scalarization", valuePhiScalarizationBodies).when(hashLink),
		IrFunctionStages.programStage("scalar-replacement", scalarReplacement),
		IrFunctionStages.programStage("nullable-scalar-flow", nullableScalarFlow),
		IrFunctionStages.programStage("late-enum-tag-escapes", lateEnumTagEscapes),
		IrFunctionStages.programStage(compiler.ir.passes.objects.IrDevirtualization.STAGE,
			compiler.ir.passes.objects.IrDevirtualization.stage).when(devirtualizes),
		new IrStage("inliner", inliner),
		IrFunctionStages.programStage(compiler.ir.passes.scalars.IrEscapeSroa.STAGE,
			compiler.ir.passes.scalars.IrEscapeSroa.stage),
		IrFunctionStages.programStage(compiler.ir.passes.arrays.IrBoundsCheckElimination.STAGE,
			compiler.ir.passes.arrays.IrBoundsCheckElimination.stage),
		IrFunctionStages.programStage(compiler.ir.passes.loops.IrLicm.STAGE,
			compiler.ir.passes.loops.IrLicm.stage),
		IrFunctionStages.programStage(compiler.ir.verify.IrVerifyStage.IrVerifyAnswers.SPACE,
			verifier).when(verifiesHere),
		new IrStage("verifier-check", verifierCheck).when(checksVerification)
	]);

	/** The enums each function names, read at the enum specializations (`IrEnumRuntimeSpecializations.mentionsAt`). */
	@:processWide("a step's declaration, only ever read")
	static final ENUM_MENTIONS = IrEnumRuntimeSpecializations.mentionsAt("enum-specializations");

	/**
	 * Everything the session's memos hold (`IrStageMemos`), each declared by the step that keeps it: the session registers it all
	 * when it starts. A function, not a static: each declaration is a static of its step's class.
	 */
	public static function memoDeclarations():compiler.ir.reuse.IrStageMemos.IrMemoDeclarations {
		var stages = [for (stage in assembly.stages) if (stage.memoizes) stage.name];
		for (stage in target.stages)
			if (stage.memoizes && stages.indexOf(stage.name) < 0)
				stages.push(stage.name);
		// The stages that run a pass with memos from within another stage.
		for (name in [
			compiler.ir.passes.arrays.IrArrayFactory.IrArrayFactoryPass.STAGE,
			compiler.ir.passes.arrays.IrValueArrayScalarLowering.STAGE,
			compiler.ir.passes.arrays.IrValueArrayProgramRewrite.STAGE
		])
			if (stages.indexOf(name) < 0)
				stages.push(name);
		return new compiler.ir.reuse.IrStageMemos.IrMemoDeclarations([
			compiler.abi.PositionalName.PRINTS,
			IrClassTypeTests.PLANS,
			IrEntryPrune.STUBS,
			compiler.ir.passes.objects.IrInterfaceDispatch.PLANS,
			compiler.ir.passes.enums.IrInlineEnumLowering.IrInlineEnumLoweringPass.WORD_NATIVES,
			compiler.ir.analysis.IrEnumEscapeReach.STORES,
			compiler.ir.analysis.IrInitializationCalls.CALLS,
			compiler.ir.analysis.IrInitializationCalls.STORES,
			IrClosedEnumTagAbi.ESCAPES,
			IrEnumDynamicDispatch.BOXES_OF,
			compiler.ir.passes.enums.IrInlineEnumEligibility.USES,
			compiler.ir.passes.enums.IrInlineEnumPayloads.ESCAPES,
			IrInliner.CALL_EDGES,
			IrScalarArguments.CLOSURE_NAMES,
			IrScalarClosures.USES,
			IrProgramAssembler.RUNTIME_NEEDS,
			IrEntryPrune.INITIALIZER_SUMMARY
		], [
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
			IrNullableScalarFlow.CHOICE,
			compiler.ir.passes.nullability.IrOptionalScalarFlow.CHOICE,
			IrScalarArguments.CHOICE,
			IrScalarClosures.CHOICE,
			IrRuntimeSurface.NEEDS_STEP
		], [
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

	/** The names the prune check of a stage reports when it covers more than the stage. */
	static inline final REFLECTION = "object-reflection and nullable-scalar-fields";

	// Predicates.

	static function walking(assembly:IrAssembly, context:IrPipelineContext):Bool
		return context.walkFromEntry && assembly.objects != null;

	static function pruning(assembly:IrAssembly, context:IrPipelineContext):Bool
		return context.pruneFromEntry && assembly.objects != null;

	static function hasObjects(assembly:IrAssembly, context:IrPipelineContext):Bool
		return assembly.objects != null;

	static function hasInterfaces(assembly:IrAssembly, context:IrPipelineContext):Bool
		return assembly.objects != null && assembly.interfaces != null;

	static function hasOptionalFields(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var objects = assembly.objects;
		return objects != null && IrOptionalFieldStorage.hasPlans(objects);
	}

	static function hasReflectable(assembly:IrAssembly, context:IrPipelineContext):Bool
		return assembly.objects != null && assembly.reflectableObjects != null;

	static function reportsReachability(assembly:IrAssembly, context:IrPipelineContext):Bool
		return assembly.objects != null && IrReachabilityReport.enabled();

	static function exportsFunctions(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var exported = context.exportedFunctions;
		return exported != null && exported.length > 0;
	}

	/** Interface calls go through the class id dispatch entries on HashLink; the Wasm targets still dispatch at each call. */
	static function lowersEnums(assembly:IrAssembly, context:IrPipelineContext):Bool
		return context.laneTarget != null;

	static function closesEnumTags(program:IrProgram, context:IrPipelineContext):Bool
		return !context.developmentMetadata && !context.livePatching;

	static function inlinesEnumPayloads(program:IrProgram, context:IrPipelineContext):Bool
		return !context.livePatching && IrInlineEnumPayloads.hasCandidates(program);

	static function devirtualizes(program:IrProgram, context:IrPipelineContext):Bool
		return !context.livePatching;

	static function wasm(program:IrProgram, context:IrPipelineContext):Bool
		return context.isWasm();

	static function hashLink(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm();

	static function wasmWithoutLanes(program:IrProgram, context:IrPipelineContext):Bool
		return context.isWasm() && !wasmValueLanes(program, context);

	static function wasmValueLanes(program:IrProgram, context:IrPipelineContext):Bool
		return context.isWasm()
			&& (context.laneTarget == IrValueLaneTarget.Wasm32 || context.laneTarget == IrValueLaneTarget.WasmGc);

	static function verifiesHere(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm() && context.options.verifyIr;

	static function checksVerification(program:IrProgram, context:IrPipelineContext):Bool
		return !context.isWasm() && context.options.checkReuse;

	// Assembly stages.

	/** Before anything walks the program, so a branch that cannot be taken links nothing it calls. */
	static function constantBranches(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrConstantBranches(context.passScratch);

	/** What the prune walks: the program as it stands, with `functions`. */
	static function pruneInputOf(assembly:IrAssembly, context:IrPipelineContext,
			functions:Array<IrFunction>):IrProgram {
		var entryPoint = context.entryPoint,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			natives = assembly.natives,
			cNatives = assembly.cNatives;
		var input = new IrProgram(entryPoint == null ? "main" : entryPoint);
		input.objects = assembly.objects;
		input.interfaces = interfaces == null ? [] : interfaces;
		input.enums = enums == null ? [] : enums;
		input.staticFields = staticFields == null ? [] : staticFields;
		input.functions = functions;
		input.natives = natives == null ? [] : natives;
		input.cNatives = cNatives == null ? [] : cNatives;
		IrProgramIndex.of(input).adopt(assembly.index);
		return input;
	}

	/**
	 * What a plain build's prune keeps (docs/design/REACHABILITY_WALK.md): the roots are the entry function, the initializers `__init` runs and
	 * the exported functions; the reflection helpers are generated after the walk, so what they will call is reached through these
	 * dependencies.
	 */
	static function pruneDependencies(assembly:IrAssembly,
			functions:Array<IrFunction>):compiler.ir.analysis.IrTypeAwareWalk.IrClassDependencies {
		var facts = assembly.generator.facts,
			observable = [for (name in facts.observableFieldBits.keys()) name],
			objectTable:Null<Map<String, IrObject>> = null,
			present:Map<String, Bool> = [];
		observable.sort(Reflect.compare);
		// The tables are made on the walk's first question: a walk a session keeps asks none.
		function dependencies(className:String, symbol:String):Array<String> {
			var objects = objectTable;
			if (objects == null) {
				objects = [for (object in assembly.objects) object.name => object];
				objectTable = objects;
				for (fn in functions)
					present.set(fn.name, true);
			}
			return IrObjectReflection.dependencies(objects, facts.observableFieldBits, className, symbol,
				name -> present.exists(name));
		}
		return {
			inputs: "observable-bits " + observable.join(" "),
			symbols: IrObjectReflection.helperSymbols(),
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
	static function dispatchWalk(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var functions = assembly.functions;
		var walk = IrEntryPrune.walk(pruneInputOf(assembly, context, functions), context.pruneRoots,
			IrEntryPrune.DISPATCH_WALK, pruneDependencies(assembly, functions), context.stageMemos);
		assembly.dispatchWalk = walk;
		assembly.reachedNatives = walk.calledNatives;
		if (context.pruneFromEntry)
			assembly.unreached = [for (fn in functions) if (!walk.reached.exists(fn.name)) fn.name => true];
		return assembly;
	}

	static function enumDynamicDispatchInput(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var entryPoint = context.entryPoint,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			natives = assembly.natives,
			cNatives = assembly.cNatives;
		var reflectionInput = new IrProgram(entryPoint == null ? "main" : entryPoint);
		reflectionInput.objects = assembly.objects;
		reflectionInput.interfaces = interfaces == null ? [] : interfaces;
		reflectionInput.enums = enums == null ? [] : enums;
		reflectionInput.staticFields = staticFields == null ? [] : staticFields;
		reflectionInput.functions = assembly.functions;
		reflectionInput.natives = natives == null ? [] : natives;
		reflectionInput.cNatives = cNatives == null ? [] : cNatives;
		// The reflection decisions of the enum dispatch read what reached code does, not what every loaded module declares.
		reflectionInput.reachedNatives = assembly.reachedNatives;
		var walk = assembly.dispatchWalk;
		if (walk != null && context.pruneFromEntry) {
			reflectionInput.functions = [for (fn in assembly.functions) if (walk.reached.exists(fn.name)) fn];
			reflectionInput.natives =
				[for (native in reflectionInput.natives) if (walk.calledNatives.exists(native.name)) native];
			reflectionInput.cNatives =
				[for (native in reflectionInput.cNatives) if (walk.calledNatives.exists(native.name)) native];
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
			walk == null ? null : walk.createdClasses, context.passScratch.bodyBuilder,
			derivedHelpers(IrValueDynamicDispatch.STAGE, context));
	}

	static function genericOwnerErasure(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		// Method values first: a bound method of an erased generic owner calls an erased operation, which erasure then makes.
		var declarations = IrProgramIndex.ofAssembly(assembly);
		IrMethodReferences.generate(assembly.functions, declarations, context.stageMemos,
			derivedHelpers(IrMethodReferences.STAGE, context));
		IrGenericOwnerErasure.generate(assembly.generator.facts, assembly.functions, declarations,
			context.stageMemos,
			derivedHelpers(IrGenericOwnerErasure.STAGE, context));
		return assembly;
	}

	/** Every method slot keeps its topmost declaration's signature; overrides that lower to another get a bridge in the slot. */
	static function overrideBridges(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrOverrideBridges(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder);

	static function bridgedObjects(assembly:IrAssembly, pass:IrFunctionPass):Void
		assembly.objects = cast(pass, IrOverrideBridges).objects;

	/**
	 * The prune point (docs/design/REACHABILITY_WALK.md): after the enum providers and generic owner erasure, which settle the class names and the
	 * helpers, and before every later pass. The entry function is created last, so the roots are what it calls: main, and the
	 * initializers `__init` runs. With `--check-reuse`, after each later stage that checks the prune nothing may call a function it
	 * removed (the failure of 2026-11-10).
	 */
	static function entryPrune(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var functions = assembly.functions;
		// The prune stubs methods in place, so the bodies a live layout's runtime surface reads are taken first.
		var before = context.declaredMethods ? functions.copy() : null;
		var pruneInput = pruneInputOf(assembly, context, functions);
		var pruned = IrEntryPrune.run(pruneInput, context.pruneRoots,
			[for (fn in context.staticInitializers ?? []) fn.name], pruneDependencies(assembly, functions),
			context.stageMemos, context.declaredMethods);
		context.pruned = pruned.removed;
		context.stubbed = pruned.stubbed;
		context.uninitialized = pruned.uninitialized;
		if (before != null)
			context.unreachedBodies = [
				for (fn in before)
					if (pruned.removed.exists(fn.name) || pruned.stubbed.exists(fn.name)) fn
			];
		context.prunedMethods = pruned.removedMethods;
		assembly.reachedNatives = pruned.calledNatives;
		assembly.functions = pruneInput.functions;
		assembly.objects = pruneInput.objects;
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
		var objects = assembly.objects;
		if (objects != null)
			for (box in cast(pass, IrValueInterfaceBoxes).made) {
				objects.push(box);
				assembly.interfaceBoxes.set(box.name, true);
			}
	}

	static function typedInterfaceCalls(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrTypedInterfaceCalls(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder);

	/**
	 * The typed dispatchers the calls ask for, each with an entry per implementing object, generated with their value
	 * conversions boxed (`IrValueInterfaceBoxes`), as the program's own functions were before them.
	 */
	static function typedInterfaceDispatch(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var functions = assembly.functions,
			start = functions.length,
			declarations = IrProgramIndex.ofAssembly(assembly);
		IrTypedDispatch.generate(functions, declarations, IrTypedDispatch.AT_DISPATCH, context.stageMemos,
			context.passScratch.bodyBuilder);
		if (functions.length > start) {
			var existing = functions.slice(0, start), walk = assembly.dispatchWalk;
			assembly.functions = existing.concat(IrValueInterfaceBoxes.rewriteDerived("typed-interface-boxes",
				functions.slice(start), declarations, existing, context.stageMemos, context.passScratch.bodyBuilder,
				walk == null ? null : walk.createdClasses));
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
				&& context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm;
		if (objects != null)
			context.classIds = walk == null || retainsObjects ? IrClassIds.assignClasses(context.classIds,
				objects) : IrClassIds.numberClasses(context.classIds, objects,
				name -> walk.createdClasses.exists(name) || assembly.interfaceBoxes.exists(name));
		return assembly;
	}

	static function interfaceCalls(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrInterfaceCalls(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder);

	/** The dispatch entries the interface calls name, from the classes and the ids the `class-ids` stage gave them. */
	static function interfaceDispatch(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var classIds = context.classIds;
		if (classIds == null)
			throw new InternalError("Interface dispatch needs the class ids");
		// Only a live HashLink session can be handed another load's objects (a reload keeps those a host retained). A Wasm patch keeps
		// every live type's id (`WasmTypeIdPlan.compatibleWith`), and a build that is not live loads nothing else, so its objects are
		// always its own.
		var functions = assembly.functions,
			foreignObjects = context.livePatching
				&& context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm;
		IrInterfaceDispatch.generate(functions, IrProgramIndex.ofAssembly(assembly), classIds, foreignObjects,
			!context.livePatching,
			context.stageMemos, context.passScratch.bodyBuilder);
		var natives = assembly.natives;
		if (foreignObjects && natives != null
			&& !Lambda.exists(natives, native -> native.name == IrInterfaceDispatch.METHOD)
			&& Lambda.exists(functions, fn -> IrInterfaceDispatch.isEntry(fn.name)))
			natives.push(IrInterfaceDispatch.METHOD_NATIVE);
		return assembly;
	}

	/**
	 * Whether a class id type test (`IrClassTypeTests`) can answer for every object the program meets: its ids are the program's, and
	 * no object of another load reaches it. A live HashLink session hands a reloaded program the objects it kept, whose ids an
	 * earlier build gave; a Wasm patch keeps every live type's id (`WasmTypeIdPlan.compatibleWith`).
	 */
	static function numbersClasses(assembly:IrAssembly, context:IrPipelineContext):Bool {
		var classIds = context.classIds;
		return assembly.objects != null && classIds != null && classIds.ofProgram && classIds.subtrees != null
			&& !(context.livePatching && context.profile.kind != compiler.ir.pipeline.TargetProfile.TargetKind.Wasm);
	}

	static function classTypeTests(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var classIds = context.classIds;
		if (classIds == null)
			throw new InternalError("Class type tests need the class ids");
		var memos = context.stageMemos;
		return new IrClassTypeTests(IrProgramIndex.ofAssembly(assembly), classIds, memos,
			context.passScratch.bodyBuilder);
	}

	/** Declares the class id read the type test helpers call, when some were made. */
	static function classIdNative(assembly:IrAssembly, pass:IrFunctionPass):Void {
		var natives = assembly.natives;
		if (natives != null && (cast pass:IrClassTypeTests).madeHelpers()
			&& !Lambda.exists(natives, native -> native.name == IrClassTypeTests.CLASS_ID))
			natives.push(IrClassTypeTests.CLASS_ID_NATIVE);
	}

	/** HashLink checks object casts itself, but interface casts need checks on every target. */
	static function checkedDynamicCasts(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrCheckedDynamicCasts(IrProgramIndex.ofAssembly(assembly),
			assembly.generator.profile.nativeReflectionDispatch,
			null,
			false,
			false, IrCheckedDynamicCasts.STAGE, context.stageMemos,
			context.passScratch.bodyBuilder);

	static function exportedFunctions(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrExportedFunctions(context.exportedFunctions ?? []);

	/** Choose source enum storage before optional-flow and reflection helpers choose their ABI. */
	static function enumSpecializations(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		if (context.canonicalObjects == null)
			throw new InternalError("Inline enum lowering requires canonical objects");
		var entryPoint = context.entryPoint,
			objects = assembly.objects,
			interfaces = assembly.interfaces,
			enums = assembly.enums,
			staticFields = assembly.staticFields,
			natives = assembly.natives,
			cNatives = assembly.cNatives;
		var enumInput = new IrProgram(entryPoint == null ? "main" : entryPoint);
		enumInput.functions = assembly.functions;
		enumInput.reachedNatives = assembly.reachedNatives;
		enumInput.objects = objects == null ? [] : objects;
		enumInput.interfaces = interfaces == null ? [] : interfaces;
		enumInput.staticFields = staticFields == null ? [] : staticFields;
		enumInput.natives = natives == null ? [] : natives;
		enumInput.cNatives = cNatives == null ? [] : cNatives;
		enumInput.enums = IrEnumRuntimeSpecializations.materialize(enums == null ? [] : enums, assembly.functions,
			enumInput.objects, enumInput.staticFields, enumInput.natives, enumInput.interfaces, enumInput.cNatives,
			ENUM_MENTIONS, context.stageMemos);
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

	static function inlineEnums(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var enumOutput = IrInlineEnumLowering.run(assembly.enumInput, context.laneTarget, context.canonicalObjects,
			assembly.reflectableObjects, context.passScratch.bodyBuilder, context.stageMemos);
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
		var view = new IrProgram(context.entryPoint);
		if (assembly.objects != null)
			view.objects = assembly.objects;
		if (assembly.interfaces != null)
			view.interfaces = assembly.interfaces;
		if (assembly.enums != null)
			view.enums = assembly.enums;
		if (assembly.staticFields != null)
			view.staticFields = assembly.staticFields;
		if (assembly.natives != null)
			view.natives = assembly.natives;
		if (assembly.cNatives != null)
			view.cNatives = assembly.cNatives;
		return new IrOptionalScalarFlow(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder,
			context.stageMemos, view);
	}

	static function staticNullChecks(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass
		return new IrStaticNullChecks(IrProgramIndex.ofAssembly(assembly), context.passScratch.bodyBuilder,
			context.stageMemos);

	/**
	 * Value objects, interface boxes and anonymous records are reflectable too, besides the classes the typed program lists; not
	 * an inline enum's values or a nullable scalar result's pairs, which no program sees as values.
	 */
	static function reflectableObjects(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var reflectable = assembly.reflectableObjects.copy();
		var known:Map<String, Bool> = [for (name in reflectable) name => true];
		for (object in assembly.objects)
			if ((object.isValue
				|| StringTools.startsWith(object.name, IrValueInterfaceBoxes.BOX_PREFIX)
				|| compiler.semantic.SemanticSignature.isAnonymousName(object.name))
				&& !StringTools.startsWith(object.name, IrInlineEnumLayout.VALUE_PREFIX)
				&& !IrNullableScalarFlow.isResultObject(object.name)
				&& !known.exists(object.name)) {
				reflectable.push(object.name);
				known.set(object.name, true);
			}
		assembly.reflectableObjects = reflectable;
		return assembly;
	}

	static function objectReflection(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		assembly.generatedStart = assembly.functions.length;
		var generator = assembly.generator;
		assembly.natives = IrObjectReflection.generate(generator.facts, assembly.natives, assembly.objects,
			assembly.reflectableObjects, assembly.functions, generator.profile.nativeReflectionDispatch,
			assembly.reachedNatives, context.options.checkReuse,
			derivedHelpers(IrObjectReflection.STAGE, context));
		freezeKept(assembly.functions, context);
		return assembly;
	}

	/** What `stage` derives its helpers through (`IrDerivedHelpers`), in the session's memo when there is one. */
	static function derivedHelpers(stage:String, context:IrPipelineContext):IrDerivedHelpers
		return new IrDerivedHelpers(stage, context.stageMemos, context.passScratch.bodyBuilder);

	/** Freezes the bodies of `functions` in a session, where the database keeps them. */
	static function freezeKept(functions:Array<IrFunction>, context:IrPipelineContext):Void {
		if (!context.options.keepSession)
			return;
		var builder = context.passScratch.bodyBuilder;
		for (fn in functions)
			fn.freeze(builder);
	}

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
				assembly.generator.profile.nativeReflectionDispatch,
				existing,
				true,
				true, context.passScratch.bodyBuilder, context.stageMemos));
		}
		return assembly;
	}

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

	static function runtimeSurface(assembly:IrAssembly, context:IrPipelineContext):IrAssembly {
		var program = IrProgramAssembler.finish(assembly, context);
		assembly.program = program;
		// From here the stages work on the finished program's functions.
		assembly.functions = program.functions;
		return assembly;
	}

	static function assemblyEnumTagEscapes(assembly:IrAssembly, context:IrPipelineContext):IrFunctionPass {
		var program = assembly.program;
		if (program == null)
			throw new InternalError("The enum tag escapes run on the finished program");
		return new IrTagEscapesPass(program, context.passScratch.bodyBuilder);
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

	static function valueArrayRewrite(program:IrProgram, context:IrPipelineContext):IrProgram {
		var laneTarget = context.laneTarget;
		IrValueArrayProgramRewrite.rewriteAll(program, laneTarget == IrValueLaneTarget.HashLink ? 64 : 32, laneTarget,
			context.passScratch, context.stageMemos);
		return program;
	}

	static function inlineEnumPayloads(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrInlineEnumPayloads(program, context.reflectable, context.passScratch.bodyBuilder,
			context.stageMemos, context.laneTarget == IrValueLaneTarget.HashLink);

	static function inlineEnumPayloadsProgram(program:IrProgram, pass:IrFunctionPass):IrProgram
		return cast(pass, IrInlineEnumPayloads).result();

	/**
	 * Value joins are scalarized before `scalar-arguments` (`scalar-argument-joins`), before the scalar call ABI is chosen; its call rewrite can
	 * introduce further value joins, so `value-phi-scalarization` runs again after it.
	 */
	static function valueConstructors(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrValueConstructors(program, context.passScratch, context.stageMemos);

	/** The last value phi scalarization before scalar replacement. */
	static function valuePhiScalarizationBodies(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return IrValuePhiScalarization.pass(program, context.passScratch, context.stageMemos);

	/** Wasm's scalar argument ABI, with value lanes. */
	static function scalarArgumentsOnly(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrScalarArguments(program, true, context.passScratch, context.stageMemos);

	/** HashLink's scalar argument and result ABI. */
	static function scalarArguments(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrScalarArguments(program, false, context.passScratch, context.stageMemos);

	static function scalarClosures(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrScalarClosures(program, context.passScratch, context.stageMemos);

	static function scalarReplacementObjects(program:IrProgram, context:IrPipelineContext):IrProgram {
		context.scalarObjects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		return program;
	}

	/** A function that allocates a value object is rewritten (`IrValueObjectRows`). */
	static function scalarReplacement(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var scalarObjects = context.scalarObjects,
			hashLink = !context.isWasm(),
			scratch = context.passScratch,
			memos = context.stageMemos;
		return new IrValueObjectRows(IrOpcode.ValueInit, scalarObjects, scratch.bodyBuilder,
			fn -> IrScalarReplacement.rewriteBody(fn, scalarObjects,
			memos == null ? compiler.ir.model.IrPassScratch.worker() : scratch, false, hashLink),
			compiler.ir.passes.values.IrInlineValueLayout.declarationsFact(program.objects, memos),
			memos == null);
	}

	static function nullableScalarFlow(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrNullableScalarFlow(program, context.passScratch, context.stageMemos,
			context.options.checkReuse, context.isWasm() ? ValuePair : ResultArea);

	/** Also after the retained HashLink assembly's adapters, which can introduce fresh nominal-tag escapes. */
	static function lateEnumTagEscapes(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return new IrTagEscapesPass(program, context.passScratch.bodyBuilder);

	/** Runs also when only load/store forwarding is enabled: it compares and publishes the final IR. */
	static function inliner(program:IrProgram, context:IrPipelineContext):IrProgram {
		var cache = context.inlineCache;
		if (cache == null)
			throw new InternalError("The inliner stage needs the session's inline cache");
		context.inlinerChanged = IrInliner.run(program, cache, context.profile, context.options,
			context.instrumentScope, context.stageMemos, context.passScratch);
		compiler.ir.tools.IrAllocationReport.report(program, context.sources);
		var memos = context.stageMemos;
		// `--check-reuse`: what the session keeps for the next compile is frozen, so no stage of this one changed it in place.
		if (context.options.checkReuse && context.options.keepSession) {
			var unfrozen = cache.unfrozen();
			if (unfrozen == null && memos != null)
				unfrozen = memos.inliner().unfrozen();
			if (unfrozen != null)
				throw new InternalError('--check-reuse: the inliner keeps $unfrozen with a body that is not frozen');
		}
		return program;
	}

	/**
	 * HashLink has its scalar closure ABI here. Wasm verifies after its target-specific closure escape adapters exist. In a session a
	 * function is verified again only when it or what it read of the program changed (`IrVerifyStage`).
	 */
	static function verifier(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var memos = context.stageMemos;
		return new IrVerifyStage(program, memos == null ? null : memos.verifyAnswers, context.options.checkIrBody);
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
