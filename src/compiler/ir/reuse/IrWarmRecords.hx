package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.ir.IrFunction;

/**
 * What the warm caches of the IR stages hold (`IrStageMemos`, `IrWarmCache`): one record per pass, named for what that pass kept
 * of the last build.
 */
typedef IrEnumRuntimeSpecCache = {
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final mentions:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final result:Array<compiler.ir.Ir.IrEnum>;
}

typedef IrTagEscapesCache = {
	var preparedRun:Int;
	final eligibleNames:Array<String>;
	final functionsIn:Array<IrFunction>;
	final boxNames:SymbolMap<String>;
	final unboxNames:SymbolMap<String>;
	final adapterEnums:SymbolMap<String>;
	final tags:Bool;
}

typedef IrEnumTagLoweringCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final functionsIn:Array<IrFunction>;
	final summariesIn:Array<Int>;
	final names:SymbolMap<Bool>;
	final dynamicUnboxes:SymbolMap<compiler.ir.Ir.IrType>;
	final tagEqualities:SymbolMap<Bool>;
	final equalityIndices:Array<Int>;
	final nativeWrappers:SymbolMap<String>;
	final generated:Array<IrFunction>;
	final generatedByName:SymbolMap<IrFunction>;
	final rewrittenGenerated:Array<IrFunction>;
	final wrapperRequired:Array<String>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final staticsOut:Array<compiler.ir.Ir.IrStaticField>;
	final interfacesOut:Array<compiler.ir.Ir.IrInterface>;
	final enumsOut:Array<compiler.ir.Ir.IrEnum>;
	final boxNames:SymbolMap<String>;
	final unboxNames:SymbolMap<String>;
	final adapterEnums:SymbolMap<String>;
	final tags:Bool;
	final changing:Array<Int>;
	var finishKeptEqualities:Null<SymbolMap<Bool>>;
	var finishEqualityNames:Null<SymbolMap<Bool>>;
	var finishRequiredNames:Null<Array<String>>;
	var finishBaselineIn:Null<Array<IrFunction>>;

	/** The stage run whose `finish` last updated `finishBaselineIn` (`IrStageRun.number`); 0 when none. */
	var finishedRun:Int;
	var finishResultOut:Null<Array<IrFunction>>;
	var finishOutIndexOfIn:Null<Array<Int>>;
	var finishAdapterSlots:Null<Array<Int>>;
	var finishHasNative:Bool;
	var finishNativesOut:Null<Array<compiler.ir.Ir.IrNative>>;
}

typedef IrInterfaceDispatchCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds, kept up to date by each reuse; 0 when none. */
	var received:Int;
	final asked:Array<String>;
	final objects:Array<compiler.ir.Ir.IrObject>;
	final interfaces:Array<compiler.ir.Ir.IrInterface>;
	final classIds:Map<String, Int>;
	final ofProgram:Bool;
	final foreignObjects:Bool;
	final spliced:Bool;
	final functionsIn:Array<IrFunction>;
	final madeEntries:Array<IrFunction>;
	final positions:Array<Int>;
	final planSlots:Array<Int>;
	final derivedSlots:Array<Int>;
}

typedef IrGenericOwnerErasureCache = {
	var received:Int;
	final facts:compiler.ir.pipeline.ProgramFacts;
	final objects:Array<compiler.ir.Ir.IrObject>;
	var functionsIn:Array<IrFunction>;
	final generated:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}

typedef IrEntryPruneCache = {
	var receivedRun:Int;
	var sentRun:Int;
	final declaredMethods:Bool;

	/** The walk last pruned by, and the revision of the liveness it published (`IrLiveness.changedIn`). */
	var walked:compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;

	var liveness:Int;
	final roots:Array<String>;
	final initializers:Array<String>;
	final initializerSet:SymbolMap<Bool>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	var functionsIn:Array<IrFunction>;
	var keptOutIndex:Array<Int>;
	final functionsOut:Array<IrFunction>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final stubSlots:Array<Int>;
	final initDerivedSlots:Array<Int>;
	final result:compiler.ir.analysis.IrEntryPrune.IrPruneResult;
}

typedef IrDispatchWalkCache = {
	/** The walk the unreached set was made from, and the revision of the liveness it published (`IrLiveness.changedIn`). */
	var walked:compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult;

	var liveness:Int;

	/** The keys (`IrSymbol.functionKey`) of the functions the set was made for, in their order: the cache holds none of them. */
	var keys:Array<Int>;

	var unreached:Map<String, Bool>;
}

typedef IrTypedDispatchPlacement = {
	final index:Int;
	final fn:IrFunction;
}

typedef IrTypedDispatchCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds, kept up to date by each reuse; 0 when none. */
	var received:Int;
	final requests:Array<compiler.ir.passes.objects.IrTypedDispatch.IrTypedDispatchRequest>;
	final objects:Array<compiler.ir.Ir.IrObject>;
	final interfaces:Array<compiler.ir.Ir.IrInterface>;
	final createdClasses:Null<Map<String, Bool>>;
	final interfaceBoxes:Null<Map<String, Bool>>;
	final functionsIn:Array<IrFunction>;
	final sensitiveNames:SymbolMap<Bool>;
	final placements:Array<IrTypedDispatchPlacement>;
	final derivedSlots:Array<Int>;
}

typedef IrEnumDynamicDispatchInputCache = {

	/** The revision of the dispatch walk's liveness the filtered functions were made from (`IrLiveness.changedIn`). */
	var liveness:Int;
	final pruneFromEntry:Bool;
	final entryPoint:Null<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	var functionsIn:Array<IrFunction>;
	var reachedPosOfIndex:Array<Int>;
	var functionsOut:Array<IrFunction>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final cNativesOut:Array<compiler.ir.Ir.IrCNative>;
}

typedef IrEnumDynamicDispatchCache = {
	var preparedRun:Int;
	var unreached:Null<Map<String, Bool>>;
	final hasReflection:Bool;
	final usedReflection:Bool;
	final reflectable:Null<Array<String>>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final reachedNatives:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	var functionsIn:Array<IrFunction>;
	var summariesIn:Array<Int>;
	final sensitiveNames:SymbolMap<Bool>;
	final requests:SymbolMap<compiler.ir.Ir.IrType>;
	final requestedIds:Array<String>;
	final equalities:SymbolMap<String>;
	final reflectiveEqualities:SymbolMap<String>;
	final boxNames:SymbolMap<String>;
	final viewNames:SymbolMap<String>;
	final unboxNames:SymbolMap<String>;
	final taken:SymbolMap<Bool>;
	final needsEqual:Bool;
	final needsReflect:Bool;
	final dropped:SymbolMap<Bool>;
	final encodings:SymbolMap<String>;
	final made:Array<IrFunction>;
	var finishBaselineIn:Null<Array<IrFunction>>;
	var finishedRun:Int;
	/** What `finish` returned last build, its own copy: never the array the stages after it were given. */
	var finishTemplate:Null<Array<IrFunction>>;
	var finishOutIndexOfIn:Null<Array<Int>>;
	var finishUnboxNames:Null<Array<String>>;
	var finishTestNames:Null<Array<String>>;
	var finishDerivedSlots:Null<Array<Int>>;
	var finishNamedKeys:Null<Array<Int>>;
}

/** `IrOptionalFieldStorage.hasPlans` of `objects`. */
typedef IrOptionalPlansCache = {
	final objects:Array<compiler.ir.Ir.IrObject>;
	final result:Bool;
}

typedef IrReflectableCache = {
	final reflectableIn:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final result:Array<String>;
}

typedef IrObjectReflectionCache = {
	final facts:compiler.ir.pipeline.ProgramFacts;
	final observableBitsPrint:String;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final reflectableIn:Array<String>;
	final entryPoint:String;
	/** The target the helpers were made for (`TargetProfile.key`). */
	final profile:String;

	/** The class ids the dispatchers searched (`IrObjectReflection.generate`), or null when they tested each layout. */
	final classIds:Null<compiler.ir.Ir.IrClassIdState>;
	final reachedIn:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	final functionsIn:Array<IrFunction>;
	final sensitiveMethodNames:SymbolMap<Bool>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final generated:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}

typedef IrClassIdsCache = {
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final retainsObjects:Bool;
	final walk:Null<compiler.ir.analysis.IrTypeAwareWalk.IrWalkResult>;
	final interfaceBoxes:Map<String, Bool>;
	final state:compiler.ir.Ir.IrClassIdState;
}

typedef IrFieldHelpersCache = {
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final helpers:Array<IrFunction>;
	final helperSlots:Array<Int>;
}

typedef IrValueDeclarationsCache = {
	final objects:Array<compiler.ir.Ir.IrObject>;
	final factId:Int;
}

typedef IrClosedEnumTagTableCache = {
	final closed:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final interfacesOut:Array<compiler.ir.Ir.IrInterface>;
	final enumsOut:Array<compiler.ir.Ir.IrEnum>;
	final staticsOut:Array<compiler.ir.Ir.IrStaticField>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final cNativesOut:Array<compiler.ir.Ir.IrCNative>;
}

typedef IrValueDynamicDispatchCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	var unreached:Null<Map<String, Bool>>;
	final createdClasses:Null<Map<String, Bool>>;
	final reachedNatives:Null<SymbolMap<Bool>>;
	var functionsIn:Array<IrFunction>;
	var summariesIn:Array<Int>;
	var escapeSigs:Null<Map<Int, Array<Int>>>;
	final requested:Array<compiler.ir.passes.values.IrValueDynamicDispatch.IrValueDynamicRequest>;
	final needsEqual:Bool;
	var hasEqualOut:Bool;
	var generatedEqual:Null<IrFunction>;
	var derivedSlot:Int;
}

typedef IrOverrideBridgesCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	var functionsIn:Array<IrFunction>;
	final methodNames:SymbolMap<Bool>;
	final byName:compiler.ir.IrObjectTable;
	final bridges:Array<IrFunction>;
	final objectsOut:Array<compiler.ir.Ir.IrObject>;
	final rewrittenByName:compiler.ir.IrObjectTable;
}

/** The types a build's reached functions let the program create, with what that was worked out from (`IrUninstantiatedTypeNulls`). */
typedef IrCreatedTypes = {
	/** The last stage run whose functions, by name and place, are the ones this was worked out from (`IrStageRun.number`). */
	var run:Int;

	final reached:Null<SymbolMap<Bool>>;
	final objects:Map<String, compiler.ir.Ir.IrObject>;
	final interfaces:Map<String, compiler.ir.Ir.IrInterface>;

	/** When what the functions create last changed (`IrContributionSummary.changedAt`). */
	final changedAt:Int;

	final types:Map<String, Bool>;

	/** Whether a function creates types by reflection, which creates every one. */
	final all:Bool;
}

typedef IrStaticNullChecksCache = {
	var preparedRun:Int;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final functionsIn:Array<IrFunction>;
	final summariesIn:Array<Int>;
	final consulted:SymbolMap<Bool>;
	final usedByMethodFallback:Bool;
	final reached:SymbolMap<Bool>;
	var finishHelperKeys:Null<Array<String>>;
	var finishMadeHelpers:Null<Array<IrFunction>>;
	var finishDerivedSlots:Null<Array<Int>>;
}

typedef IrRuntimeSurfaceCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds; 0 when none. */
	var received:Int;

	/** The run that named the last output (`IrStageChanges.producer`); 0 when the stage list may have settled it after. */
	var sent:Int;

	/** The stage run number last passed to `IrProgramAssembler.RUNTIME_MENTIONS.collect`. */
	var enumMentionsRun:Int;
	final entryPoint:Null<String>;
	final hasInit:Bool;
	final unreachedBodiesEmpty:Bool;

	/** What `functionsIn` need of the runtime, counted; null until a function's needs change. */
	var tally:Null<compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeedsTally>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final cNativesIn:Array<compiler.ir.Ir.IrCNative>;

	/** What the needs' walk was given with these natives (`IrRuntimeSurface.NEEDS_STEP`). */
	final givenNatives:Array<String>;
	final functionsIn:Array<IrFunction>;
	final sensitiveEntryNames:SymbolMap<Bool>;
	final cNativeCallerNames:SymbolMap<Bool>;
	final cNativeDerivedSlots:Array<Int>;
	final entryDerivedSlot:Int;
	final enumsOut:Array<compiler.ir.Ir.IrEnum>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final functionsOut:Array<IrFunction>;
}

typedef IrValueArrayCachedElement = {
	final element:compiler.ir.Ir.IrType;
	final slotNamespace:Int;
	final expandAll:Bool;
	final hasOptional:Bool;
	final tagUnboxes:SymbolMap<compiler.ir.Ir.IrType>;
	final dynamicCasts:SymbolMap<Bool>;
	final generated:Array<IrFunction>;
}

typedef IrValueArrayRewriteCache = {
	/** The producer (`IrStageChanges.producer`) of the functions `functionsIn` holds; 0 when none. */
	var received:Int;

	/** The run that named the last output (`IrStageChanges.producer`); 0 when none. */
	var sent:Int;

	/** The synthetic run number passed to `IrArrayFactory.lower` after element rewrites, or 0. */
	var beforeFactorySent:Int;
	final pointerBits:Int;
	final target:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final interfacesIn:Array<compiler.ir.Ir.IrInterface>;
	final staticsIn:Array<compiler.ir.Ir.IrStaticField>;
	final nativesIn:Array<compiler.ir.Ir.IrNative>;
	final functionsIn:Array<IrFunction>;
	final sensitiveNames:SymbolMap<Bool>;
	final originNames:SymbolMap<Bool>;
	final adapterNames:SymbolMap<Bool>;
	final trackedValues:SymbolMap<Bool>;
	final trackedInlineEnums:SymbolMap<Bool>;
	final cachedElements:Array<IrValueArrayCachedElement>;
	final objectTable:Null<compiler.ir.IrObjectTable>;
	final existingFunctions:SymbolMap<Bool>;
	final existingNatives:SymbolMap<Bool>;
	final hasTypedRuntime:Bool;
	final lanes:compiler.ir.IrVerifier.IrValueArrayLanes;
	final functionsOut:Array<IrFunction>;
	final nativesOut:Array<compiler.ir.Ir.IrNative>;
	final staticsOut:Array<compiler.ir.Ir.IrStaticField>;
	final derivedSlots:Array<Int>;
	final namedHelperSlots:Array<Int>;
	final addedSlots:Array<Int>;
	final stageSpaceNames:Array<String>;
}

typedef IrValueConstructorJoinsCache = {
	var preparedRun:Int;
	final scalarizeJoins:Bool;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final enumsIn:Array<compiler.ir.Ir.IrEnum>;
	final functionsIn:Array<IrFunction>;
	final candidateKeys:SymbolMap<Bool>;
	final table:compiler.ir.IrObjectTable;
	final layouts:compiler.ir.passes.values.IrInlineValueLayout;
	final packets:SymbolMap<Bool>;
	final valueObjects:compiler.ir.IrObjectTable;
	final prepared:SymbolMap<compiler.ir.IrBody>;
	final branches:SymbolMap<compiler.ir.IrBody>;
	final accessors:SymbolMap<compiler.ir.IrBody>;
	final forms:SymbolMap<Null<IrFunction>>;
	final compositeForms:SymbolMap<Int>;
	final phiFact:Int;
}

typedef IrOptionalScalarFlowCache = {
	var preparedRun:Int;
	final declarationsIn:Array<compiler.ir.Ir.IrObject>;
	final functionsIn:Array<IrFunction>;
	final candidates:SymbolMap<Bool>;
}

typedef IrScalarArgumentsPrepareCache = {
	var preparedRun:Int;
	var inputsGeneration:Int;
	final choice:compiler.ir.passes.scalars.IrScalarArguments.ScalarArgumentChoice;
	final candidates:SymbolMap<IrFunction>;
	final pinnedCandidates:SymbolMap<IrFunction>;
	final freshOnly:Map<String, Bool>;
	final terminalOnly:Map<String, Bool>;
	final updatable:Map<String, Bool>;
	final methodNames:Map<String, Bool>;
	final inputs:Map<String, Int>;
}

typedef IrScalarArgumentsFinishCache = {
	/** The choice's candidates and those with a clone made only when asked for, in publication order. */
	final candidates:Array<String>;
	final pinned:Array<String>;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	/** The clones made only when asked for that the rewrites asked for, in the order asked. */
	final asked:Array<String>;
	/** The candidate of each clone published, and its version (`IrFunction.version`). */
	final sources:Array<String>;
	final versions:Array<Int>;
	final appended:Array<IrFunction>;
	final derivedSlots:Array<Int>;
	final prepareCache:Null<IrScalarArgumentsPrepareCache>;
	final inputsGeneration:Int;
}

typedef IrNullableScalarFlowFinishCache = {
	final results:compiler.ir.passes.nullability.IrNullableScalarFlow.NullableScalarResults;
	final objectsIn:Array<compiler.ir.Ir.IrObject>;
	final candidateNames:Array<String>;
	final candidateVersions:Array<Int>;
	final candidateShapes:Array<Int>;
	final helperNames:Array<String>;
	final helperTypes:Array<compiler.ir.Ir.IrType>;
	final appended:Array<IrFunction>;
	final derivedSlots:Array<Int>;
}
