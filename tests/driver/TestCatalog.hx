package driver;

import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

typedef NamedCase = {
	var suite:String;
	var name:String;
}

typedef ProgramCase = {
	var name:String;
	var expectedExit:Int;
}

/** A program only the Wasm suites run (tests/programs/wasm-only.tsv): the driver compiles it for both Wasm targets. */
typedef WasmOnlyProgram = {
	var name:String;
	var roots:Array<String>;
}

enum CompileStep {
	/** A test main that writes the case's program to its arguments' `{output}`, run in the test mains' program (TestRunner.buildMains). */
	Generator(main:String, arguments:Array<String>);

	/** A test main that is the case's program itself, run in the test mains' program. */
	TestMain(main:String);
}

typedef ExecutableCase = {
	var suite:String;
	var name:String;
	var compile:CompileStep;
	var output:String;
	var runtimeArguments:Array<String>;
	var expectedExit:Null<Int>;
	var message:String;
}

class TestCatalog {
	static final compilerMains = [
		"ValueLaneRuntimeMain",
		"ValueConstructorDestinationMain",
		"ValueConstructorWarmMain",
		"WireFinalWarmMain",
		"RpcServiceTypingMain",
		"NullableAbstractWarmMain",
		"EnumTagStorageMain",
		"RawEnumMain",
		"FlagsMain",
		"InterpreterInt32Main",
		"EnumTagRewriteMain",
		"EnumTagEqualityMain",
		"SourceEnumTagMain",
		"GeneratedDependencyCompletionMain",
		"RetiredSourceClassMain",
		"KeyPathTypingMain",
		"KeyPathSpecMain",
		"InheritedMethodContractMain",
		"CompilerGapsMain",
		"RuntimeFastPathsMain",
		"NullReassignmentMain",
		"TypingRecoveryMain",
		"UnboundLocalsMain",
		"NonExceptionThrowsMain",
		"ExceptionPurityMain",
		"MixedArrayLiteralMain",
		"EnumTypedefConstructorMain",
		"InterfaceDefaultsMain",
		"AbstractTypeDependencyMain",
		"TestMain",
		"AuditVerifierMain",
		"IrReducibilityMain",
		"TypedRuntimeModulesMain",
		"ReachabilityPruneMain",
		"ReachabilityWarmEditMain",
		"TypedMetadataMergeMain",
		"WarmRebuildReuseMain",
		"SourceAnchorReuseMain",
		"WarmEditCatalogueMain",
		"TyperStateMain",
		"WarmStageFactsMain",
		"ManyValueArrayElementsMain",
		"StructurePrinterWarmEditMain",
		"StructureStorageWarmEditMain",
		"InlineEnumWarmEditMain",
		"ScalarArgumentsWarmEditMain",
		"NullableScalarFlowWarmEditMain",
		"OptionalScalarFlowWarmEditMain",
		"StructureOpeningsMain",
		"PostInlineStructureFoldMain",
		"EnumTextWarmEditMain",
		"HeldEnumCreationWarmEditMain",
		"HeldClassCreationWarmEditMain",
		"NonNullWarmEditMain",
		"StructuralWarmEditMain",
		"InterfaceVariablesWarmEditMain",
		"StaticExtensionsWarmEditMain",
		"PurityWarmEditMain",
		"InferredTypeWarmEditMain",
		"LazyFieldTypingMain",
		"LazyFunctionTypingMain",
		"OpenLiteralStructureMain",
		"GenericElaborationMain",
		"GenericSpecializationRequestMain",
		"GenericCallContractMain",
		"SpecializationLifecycleMain",
		"RetentionDemandMain",
		"GenericReferenceSharingMain",
		"BytesStructMain",
		"MemberBoundarySourceMain",
		"WasmBackendSessionMain",
		"PackedValuePatchMain",
		"IrVerifyStageMain",
		"InlinerMain",
		"ArgEscapeInliningMain",
		"FreshArgumentClonesMain",
		"IrEscapeSroaMain",
		"InlinerSourceIdentityMain",
		"IrStateEqualityMain",
		"IrBodyMain",
		"IrTextFileMain",
		"StaticNullCheckReuseMain",
		"LoadStoreMain",
		"StrengthReductionMain",
		"DeadPureValuesMain",
		"UninstantiatedTypeNullsMain",
		"ReceiverCheckElisionMain",
		"NonNullFactsMain",
		"NonNullArgumentsMain",
		"LoopForestMain",
		"TryHandlerGraphMain",
		"JumpThreadingMain",
		"InlineConfigurationMain",
		"LoopBoundsMain",
		"OpportunityCensusMain",
		"AllocationReportMain",
		"TypeAwareWalkMain",
		"QueryEngineMain",
		"QueryStoreMain",
		"CompilerTypeCodecMain",
		"TypedBodyRoundTripMain",
		"AstBodyRoundTripMain",
		"DeclarationChangesMain",
		"IrStoreRestartMain",
		"BackendUnitCacheRestartMain",
		"HlcLeafOptMain",
		"StoredModulesRestartMain",
		"MultiEditRestartReplayMain",
		"IrFunctionDigestMain",
		"WholeNumberMain",
		"GenericDynamicArgumentMain",
		"GenericScalarMapOwnerMain",
		"WasmClosureVerificationOrderMain",
		"WasmLocalCompactionMain",
		"WasmGcDynamicNullMain",
		"WasmGcSinglePhiMain",
		"WasmGcConstantDiamondMain",
		"WasmGcClosureWarmEditMain",
		"ScalarAbiEligibilityMain",
		"GenericStructFunctionMain",
		"GenericOwnerPolicyMain",
		"GenericOwnerRecursionMain",
		"GenericStructOwnerMain",
		"WasmHandleGcLeafMain",
		"IteratorTypeDescriptorMain",
		"TypeDescriptorInitializerMain",
		"IrTypeIdentityMain",
		"InterpreterClosureCastMain",
		"SpecializedMapIncrementalMain",
		"SpecializationMembersMain",
		"FieldAliasFlowMain",
		"MemberModuleShadowMain",
		"FinalFieldMain",
		"MemberInitializerAccessMain",
		"AbstractPropertiesMain",
		"BuiltinStaticsMain",
		"ClassPropertiesMain",
		"AbstractClassesMain",
		"FinalClassesMain",
		"InterfacePropertiesMain",
		"AbstractUncalledMembersMain",
		"EnumUncalledMethodsMain",
		"ModuleVariablesMain",
		"SignatureMetadataMain",
		"LspFileUriMain",
		"ReadOnlyPropertyMain",
		"PrivateAccessMain",
		"FinalLocalMain",
		"GenericStructuralMain",
		"ValueEqualityIncrementalMain",
		"DeclaredEqualityInliningMain",
		"DiffFingerprintDependencyMain",
		"FloatEqualityIrMain",
		"FloatHashIrMain",
		"ScalarMapIncrementalMain",
		"ObservableTrackingMain",
		"ObservableRestartMetadataMain",
		"ObservableLayoutIncrementalMain",
		"ReferenceIdentityMain",
		"NullableStructIrMain",
		"NullableScalarFlowMain",
		"NullableReceiverMain",
		"NullableScalarResultAbiMain",
		"NullableArrayFlowMain",
		"NullableStructIncrementalMain",
		"InlineValueLayoutMain",
		"InlineEnumLayoutMain",
		"SourceInlineEnumMain",
		"InlineEnumInvariantMain",
		"MethodClosureValueMain",
		"WasmScalarClosureKeyMain",
		"InlineEnumWordMain",
		"InlineEnumCarrierBoundaryMain",
		"InlineEnumScalarWordBoundaryMain",
		"InlineEnumReferenceMain",
		"InlineEnumReferenceCycleMain",
		"InlineEnumPayloadMain",
		"TextEditIntentInlineMain",
		"InlineEnumDynamicReachMain",
		"InlineEnumReflectionReachMain",
		"InlineEnumCarrierArrayMain",
		"InlineEnumArrayLayoutMain",
		"InlineEnumLogicalArrayMain",
		"InlineEnumEqualityAbiMain",
		"FunctionGlobalAbiMain",
		"ScalarClosureCarrierMain",
		"InterfaceValueDispatchMain",
		"HostExportRootsMain",
		"WasmTypedInterfaceTablesMain",
		"InlineEnumPointerWordMain",
		"WasmLinearValueArrayAccessMain",
		"ValueArrayAccessMain",
		"ValueArrayLoweringSelectionMain",
		"FieldStorageSelectionMain",
		"ScalarPreflightSelectionMain",
		"ScalarClosureSelectionMain",
		"IrIntegerBuilderMain",
		"GenericCallbackContextMain",
		"IncrementalSnapshotMain",
		"DeterministicNamesMain",
		"SourceRevisionDeterminismMain",
		"EnumEqualityHelperReuseMain",
		"SharedHelperOwnershipMain",
		"GeneratedEqualityProvenanceMain",
		"NestedAdapterRetentionMain",
		"ExternMain",
		"CaptureAnalysisMain",
		"ModuleCanonicalizerMain",
		"QualifiedMainTypeMain",
		"InlineDefaultArgumentMain",
		"DefaultArgumentTypesMain",
		"InlineEnumAbstractConstantMain",
		"InvalidationMain",
		"LambdaNameMain",
		"IrProgramAssemblerMain",
		"EnumInterpreterTypeMain",
		"EnumDynamicOrderMain",
		"InlineRequestModelMain",
		"InlinerResolvedEnumCallMain",
		"NullaryEnumCacheMain",
		"DispatchDefaultArgumentsMain",
		"OverriddenDefaultArgumentsMain",
		"NativeEnumProjectionMain",
		"ValueInterfaceHelperReuseMain",
		"NominalInterfaceTypeMain",
		"NullStringMapMain",
		"SemanticTypeMapMain",
		"EnumPayloadMetadataMain",
		"InlineEnumPayloadsMain",
		"ScalarReturnAbiMain",
		"ParallelSafetyMain",
		"NonEscapingLambdaInlineMain",
		"SemanticModelMain",
		"DeclarationAliasCacheMain",
		"RecursiveTypedefMain",
		"SemanticWorkspaceMain",
		"SemanticProgramMain",
		"LazyDeclarationTableMain",
		"TyperBoundaryMain",
		"StdlibNamesMain",
		"RuntimeNativeContractMain",
		"FunctionModifiersMain",
		"AbiMatrixMain",
		"AddedFunctionLayoutMain",
		"ChangedNativeLayoutMain",
		"TargetOnlyMain",
		"ParserRecoveryMain",
		"ScopedEscapeCheckerMain",
		"DeferControlMain",
		"EnumInterfaceConformanceMain",
		"EnumInterfaceIncrementalMain",
		"TypeConstructorCollisionMain",
		"ParserRecoveryFuzzMain",
		"ConditionalCompilationMain",
		"FunctionTypeSyntaxMain",
		"FunctionValueLanesMain",
		"UnreachableTerminatorMain",
		"ClassIdMain",
		"BuildRetentionPolicyMain",
		"LifetimeGroupsMain",
		"UnusedModuleInvarianceMain",
		"TrimTablesMain",
		"HelperRequesterIndependenceMain",
		"GenericDelimiterMain",
		"LoopNarrowingMain",
		"NullSafetyMain",
		"MapEntryFactsMain",
		"LoopFlowMain",
		"LoopArrayEffectsMain",
		"PrimitiveStringEffectsMain",
		"PrimitiveMapEffectsMain",
		"FieldAssignmentContextMain",
		"NullArrayContextMain",
		"DiagnosticLocationMain",
		"MissingImportMain",
		"BindingAnalysisMain",
		"ImplicitConstructorMain",
		"ClosureEffectsMain",
		"EscapingClosuresMain",
		"EscapingByDefaultMain",
		"ScopedSpansMain",
		"TypingWarningsMain",
		"CheckBuildParityMain",
		"LostStructChangeMain",
		"UnusedLocalsMain",
		"UnusedPrivatesMain",
		"HiddenBuiltinTypeMain",
		"UnreachableFunctionsMain",
		"UnreachableAfterTryMain",
		"WarningRulesMain",
		"StaticInitLoopWarningMain",
		"EnumVisibilityMain",
		"ModuleScopeMain",
		"EnumImportOrderMain",
		"ExpectedEnumContextMain",
		"ArrayLookupContextMain",
		"InterfaceOptionalArgumentsMain",
		"NamedArgumentsMain",
		"PlatformMethodArityMain",
		"GenericCallableAbiMain",
		"PackageRootModuleMain",
		"QualifiedStaticReceiverMain",
		"MathRandomMain",
		"EnumConstructorTypeNameMain",
		"ImportOutranksRootTypeMain",
		"SamePackageOutranksRootTypeMain",
		"DeclarationHeaderDependencyMain",
		"ImportedSecondaryEnumMain",
		"SamePackageEnumAbstractValueMain",
		"ReturnPathMain",
		"LocalTypeLoadMain",
		"ClosureNarrowingMain",
		"AmbiguousEnumAbstractValueMain",
		"MethodCallInvalidationMain",
		"OptionalParameterSignatureMain",
		"SourceManifestPathMain",
		"EnumAbstractValueShadowedByClassMain",
		"HxiInterfaceOrderMain",
		"UnreachableDeclarationMain",
		"WasmBackendMain",
		"WasmStringFinalizationMain",
		"WasmClosureReceiverRuntimeMain",
		"ReflectionTagProjectionMain",
		"EnumTagReleaseSizeMain",
		"EnumEscapeReachMain",
		"WasmDeepStructureMain",
		"CHeaderImporterMain",
		"CxxHeaderImporterMain",
		"HxiAuditMain",
		"HxiFlagsMain",
		"HxiParserMain",
		"ManagedBytesMain",
		"RawBytePointerMain",
		"CastContextMain",
		"HxiAbiMain",
		"NativeLayoutMain",
		"NativeDescriptorConformanceMain",
		"NativeAnnotationsMain",
		"StructSyntaxMain",
		"EnumConformanceMain",
		"EqualityConformanceMain",
		"ImportShadowingMain",
		"ImportOccurrencesMain",
		"AnonymousConformanceMain",
		"EnumEqualityIncrementalMain",
		"StructPropertiesMain",
		"NativeMemoryMain",
		"ModuleSourceLoaderCacheMain",
		"CompilerTypeInternMain",
		"SymbolTableMain",
		"SmallArrayMain",
		"IrGvnMain",
		"IrLicmMain",
		"IrBoundsCheckEliminationMain",
		"IrDevirtualizationMain",
		"IrEscapeSroaMain",
	];

	static final toolingMains = [
		"CliHelpMain",
		"FormatterMain",
		"FormatterGoldenMain",
		"UnusedImportsMain",
		"ImportOrderMain",
		"CompilerStaticsMain",
		"LintProjectRootsMain",
		"LintRedundantArgumentNameMain",
		"LintFixNonAsciiMain",
		"LintFunctionLambdaMain",
		"LintResizeToEmptyMain",
		"LintObjectInitializerAndBooleanMain",
		"LintPreferFinalShadowedLocalMain",
		"LintSharedMutableStaticMain",
		"LintUnboundLocalMain",
		"LintModuleNamespaceMain",
		"LintThrowNonExceptionMain",
		"LintIntegerTextMain",
		"LintMissingImportMain",
		"LintCompilerServerMain",
		"LspCheckSessionMain",
		"LanguageServiceMain",
		"LanguageServiceBuildCacheMain",
		"ImplicitConstructorServiceMain",
		"InheritedDocumentationServiceMain",
		"ProtocolMain",
		"LspProtocolMain",
		"BuildSystemMain",
		"NullSafetySettingMain",
		"WarningSettingMain",
		"SuiteRunnerBuildFailureMain",
		"ArtifactBuildMain",
		"LiveNativeShiftMain",
		"LiveStringArrayMain",
		"LivePatchFirstMain",
		"LiveRestartMain",
		"QueryStoreSessionMain",
		"LiveCompileRecoveryMain",
		"LiveHostPatchMain",
		"LiveStrictRefusalMain",
		"LiveClosureHostMain",
		"LiveStrictSignatureLambdaMain",
		"LiveLoweringReuseMain",
		"LiveKeptCheckMain",
		"ByteSinkMain",
		"InlinerCycleMain",
		"HlValidationMarksMain",
		"HlTrapRegionMain",
		"HlOpcodeTableMain",
		"HlModuleRoundTripMain",
		"FieldInitializerEditMain",
		"CodeIdentityMain",
		"IdentityPathMain",
		"RuntimeLibraryMain",
		"EqualityHelperEditMain",
		"SharedEqualityHelperEditMain",
		"SharedWireHelperEditMain",
		"StoredBuildResultMain",
		"QueryStoreDamageMain",
		"CompilerSessionMain",
		"SourceManifestChangeMain",
		"AndroidBaselineMain",
		"CompilerInputsMain",
		"CompilerKeepAliveMain",
		"MissingPathMain"
	];
	static final runtimeMains = [
		"EnumTagPatchMain",
		"WorkerNullAccessMain",
		"PluginSlotMain",
		"GcAllocationPathsMain",
		"GcCensusMain",
		"GcEmptyPagesMain",
		"GcFreeBlockMain",
		"GcOwnerPagesMain",
		"GcOwnerRetirementMain",
		"GcMarkClaimMain",
		"JitInlineAllocationMain",
		"JitBoxedAllocationMain",
		"BytesAsciiMain"
	];

	/**
	 * Named mains that measure their own allocation, which depends on the rest of the program they are in: each is built alone. The
	 * others share one program (TestRunner.buildMains).
	 */
	public static final ownProgramMains = [
		"FieldStorageSelectionMain",
		"InlinerSourceIdentityMain",
		"NonNullFactsMain",
		"ScalarClosureSelectionMain",
		"ScalarPreflightSelectionMain",
		"ValueArrayLoweringSelectionMain"
	];

	public static function namedCases():Array<NamedCase> {
		var result = [];
		for (name in compilerMains)
			result.push({suite: "compiler", name: name});
		for (name in toolingMains)
			result.push({suite: "tooling", name: name});
		for (name in runtimeMains)
			result.push({suite: "runtime", name: name});
		return result;
	}

	public static function customCases():Array<NamedCase> {
		return [{suite: "tooling", name: "source-location"}];
	}

	public static function executableCases():Array<ExecutableCase> {
		return [
			testMainCase("runtime", "driver-stdout-drain", "DriverPipeFlood", 0,
				"the driver drains a full stdout pipe while stderr remains open", ["stdout"]),
			testMainCase("runtime", "driver-stderr-drain", "DriverPipeFlood", 0,
				"the driver drains a full stderr pipe while stdout remains open", ["stderr"]),
			generatorCase("runtime", "exceptions", "ExceptionMain", "exception.hl", 42,
				"exceptions can be chained, thrown, caught, and inspected"),
			generatorCase("runtime", "nested-trap-unwind", "NestedTrapMain", "nested-trap-unwind.hl", 42,
				"nested exception handlers unwind before an early return"),
			generatorCase("runtime", "ereg", "ERegMain", "ereg.hl", 42, "regex literals and EReg operations executed"),
			generatorCase("runtime", "list", "ListMain", "list.hl", 42,
				"Array-backed List insertion and iteration executed"),
			generatorCase("runtime", "array-splice", "ArraySpliceMain", "array-splice.hl", 42,
				"Array.splice mutation and removed values executed"),
			generatorCase("runtime", "reflect-methods", "ReflectMethodsMain", "reflect-methods.hl", 42,
				"Reflect.compareMethods preserves static and bound method identity"),
			generatorCase("runtime", "null-reference", "NullReferenceMain", "null-reference.hl", 42,
				"null coerces to reference-like types while primitives remain strict"),
			generatorCase("runtime", "stdlib", "StdlibMain", "stdlib.hl", 42, "vendored stdlib compiled and executed"),
			generatorCase("runtime", "pure-call-flow", "PureCallFlowMain", "pure-call-flow.hl", 42,
				"@:pure calls preserve nullable field refinements"),
			generatorCase("runtime", "contextual-typed-lambda", "ContextualTypedLambdaMain",
				"contextual-typed-lambda.hl",
				42,
				"result-annotated callbacks infer parameters and preserve rejection after edits"),
			generatorCase("runtime", "bytes-view", "BytesViewMain", "bytes-view.hl", 42,
				"managed byte views alias their source"),
			generatorCase("runtime", "language-features", "LanguageFeaturesMain", "language-features.hl", 42,
				"self-hosted FFI language constructs compiled and executed"),
			generatorCase("runtime", "json", "JsonMain", "json.hl", 42,
				"JSON parsing, printing, reflection, Unicode, and rejection executed"),
			generatorCase("runtime", "json-wire", "JsonWireMain", "json-wire.hl", 42,
				"generated JSON and MessagePack codecs round-trip the same values and handle unknown fields"),
			generatorCase("runtime", "structural-equality", "EqualityMain", "structural-equality.hl", 42,
				"generated structural equality compares nested typedefs, enum payload arrays, maps, and floats"),
			generatorCase("runtime", "read-only-array", "ReadOnlyArrayMain", "read-only-array.hl", 42,
				"forwarded reads, indexing, and iteration work without exposing array mutation"),
			generatorCase("runtime", "final-anonymous", "FinalAnonymousMain", "final-anonymous.hl", 42,
				"final anonymous fields reject nested mutation"),
			generatorCase("runtime", "abstract-operators", "AbstractOperatorsMain", "abstract-operators.hl", 42,
				"numeric abstracts dispatch declared arithmetic, unary, and comparison operators"),
			testMainCase("tooling", "repl", "ReplMain", 0,
				"compiler-backed integer REPL expression executed"),
			testMainCase("tooling", "plugin", "PluginMain", 0,
				"stateful plugin workload executed",
				["{root}/out/plugin-runtime.hl"]),
			testMainCase("tooling", "profiler-view-model", "ProfilerViewModelMain", 0,
				"profiler view model incrementally merges revisions"),
			testMainCase("runtime", "nullable-enum-pattern", "NullableEnumPatternMain", 0,
				"nullable enum tuple and payload patterns fall through without dereferencing null"),
			testMainCase("runtime", "static-init-order", "StaticInitOrderMain", 0,
				"static initializers run in Haxe's order"),
			testMainCase("runtime", "string-escapes", "StringEscapesMain", 0,
				"string escapes decode hex, unicode, octal and quote forms in both literal kinds"),
			testMainCase("runtime", "enum-field-inference", "EnumFieldInferenceMain", 0,
				"fields initialized with enum constructors or enum abstract values infer their type"),
			testMainCase("runtime", "enum-abstract-declared-type",
				"EnumAbstractDeclaredTypeMain", 0,
				"a declared enum abstract type decides which abstract a bare value name belongs to"),
			testMainCase("runtime", "loaded-array-cast", "LoadedArrayCastMain", 0,
				"native String arrays retain compatible storage across loaded modules"),
			testMainCase("runtime", "dynamic-string", "DynamicStringMain", 0,
				"dynamic String methods retain their receiver and missing calls throw null-access errors"),
			testMainCase("runtime", "structural-iteration", "StructuralIterationMain", 0,
				"structural iterators, iterable parameters and collection-generic Lambda helpers"),
			testMainCase("runtime", "map-values", "MapValuesMain", 0,
				"string map value iteration preserves nested captures"),
			testMainCase("runtime", "instance-initializer", "InstanceInitializerMain", 0,
				"instance initializer constructor invalidation"),
			generatorCase("runtime", "object", "ObjectMain", "object.hl", 42,
				"object allocation and field access executed"),
			generatorCase("runtime", "closure", "ClosureMain", "closure.hl", 42,
				"static closure allocation and invocation executed"),
			generatorCase("runtime", "instance-closure", "InstanceClosureMain", "instance-closure.hl", 42,
				"instance closure capture ABI executed"),
			generatorCase("runtime", "collection", "CollectionMain", "collection.hl", 42,
				"native-backed collection object executed"),
			generatorCase("runtime", "array", "ArrayMain", "array.hl", 42,
				"first-class Array<Int> indexing executed"),
			generatorCase("runtime", "array-allocation", "ArrayAllocMain", "compiler-array.hl", 47,
				"compiler-owned Int/Float/Bool/String array allocation executed"),
			generatorCase("runtime", "value-struct", "ValueStructMain", "value-struct.hl", 42,
				"HSTRUCT value and HPACKED embedded field executed"),
			generatorCase("runtime", "hxi-numeric-storage", "HxiNumericStorageMain", "hxi-numeric-storage.hl", 42,
				"numeric HXI storage and mixed borrowed-buffer lifetimes survive collection"),
			generatorCase("runtime", "hxi-numeric-storage-reload", "HxiNumericStorageMain",
				"hxi-numeric-storage-reload.hl", 42,
				"program replacement rebuilds object method slots after runtime imports shrink", [
					"{output}",
					"--replace-program"
				]),
			generatorCase("runtime", "string", "StringMain", "string.hl", 42,
				"compiler-owned string concatenation executed"),
			generatorCase("runtime", "string-constants", "StringConstantsMain", "string-constants.hl", 42,
				"literals are created once in a build nothing patches"),
			generatorCase("runtime", "enum-constants", "EnumConstantsMain", "enum-constants.hl", 42,
				"a constructor without fields is made once"),
			generatorCase("runtime", "import", "ImportMain", "import.hl", 42,
				"package-qualified import executed"),
			generatorCase("runtime", "import-class", "ImportClassMain", "import-class.hl", 42,
				"imported nominal class executed"),
			generatorCase("runtime", "static-import", "StaticImportMain", "static-import.hl", 42,
				"imports of static members and module functions executed"),
			generatorCase("runtime", "namespace", "NamespaceMain", "namespace.hl", 42,
				"qualified nominal namespaces executed"),
			generatorCase("runtime", "module-sub-type", "ModuleSubTypeMain", "module-sub-type.hl", 42,
				"a secondary type named through its module resolves in the current package"),
			generatorCase("runtime", "cast-type", "CastTypeMain", "cast-type.hl", 42,
				"a type named only as a cast target loads its module"),
			generatorCase("runtime", "instance-module", "InstanceModuleMain", "instance-module.hl", 42,
				"incremental instance class executed"),
			testMainCase("runtime", "static-field", "StaticFieldMain", 0, "static fields lower to persistent globals"),
			testMainCase("runtime", "jit-int64-conversions", "JitInt64ConversionsMain", 0,
				"64-bit integers convert to Float and Int from all their bits"),
			testMainCase("runtime", "jit-dynamic-unbox", "JitDynamicUnboxMain", 0,
				"an unboxed dynamic value survives assignment in nested try blocks"),
			testMainCase("runtime", "jit-try-local-writes", "JitTryLocalWritesMain", 0,
				"locals written in try reach catch on every path into the try"),
			testMainCase("runtime", "gc-thread-handoff", "GcThreadHandoffMain", 0,
				"GC threads start and hand values over through channels while collections run"),
			testMainCase("runtime", "jit-nullable-jump-edge", "JitNullableJumpEdgeMain", 0,
				"a nullable comparison's jumps take the moves on their edges"),
			testMainCase("runtime", "jit-switch-table-edge", "JitSwitchTableEdgeMain", 0,
				"a switch's jump table takes the moves on the edge to each target"),
			testMainCase("runtime", "jit-dynamic-cast-edge", "JitDynamicCastEdgeMain", 0,
				"a cast from Dynamic gives what the class's __cast returns"),
			testMainCase("runtime", "nominal-interface-patch", "NominalInterfacePatchMain", 0,
				"declared interfaces survive live patches and module reloads"),
			testMainCase("runtime", "typed-interface-patch", "TypedInterfacePatchMain", 0,
				"typed class entries remain patchable"),
			testMainCase("runtime", "inline-patch", "InlinePatchMain", 0,
				"a callee edit patches every function that inlined it"),
			testMainCase("runtime", "try-exit-patch", "TryExitPatchMain", 0,
				"a function that leaves a try body early is patchable"),
			testMainCase("runtime", "native-closure-patch", "NativeClosurePatchMain", 0,
				"a function that takes a native as a value is patchable"),
			testMainCase("runtime", "array-write-patch", "ArrayWritePatchMain", 0,
				"a function that writes an array element is patchable"),
			testMainCase("runtime", "stable-lambda-patch", "StableLambdaPatchMain", 0,
				"lambdas keep their names when code around them moves"),
			testMainCase("runtime", "generated-function-renumbering",
				"GeneratedFunctionRenumberingMain", 0,
				"edits that renumber lambdas or function adapters never reroute stored closures"),
			testMainCase("runtime", "added-function-patch", "AddedFunctionPatchMain", 0,
				"edits that add functions patch the running module"),
			testMainCase("runtime", "added-static-caller", "AddedStaticCallerMain", 0,
				"an added static function that existing methods start calling patches the running module"),
			testMainCase("runtime", "live-object-layout", "LiveObjectLayoutMain", 0,
				"fields added to running classes patch existing objects, and edits a patch cannot make reload with reasons"),
			testMainCase("runtime", "live-optional-scalar", "LiveOptionalScalarMain", 0,
				"scalar optional call clones follow edits with and without inlining"),
			testMainCase("runtime", "added-lambda-patch", "AddedLambdaPatchMain", 0,
				"adding a lambda beside others patches the running module and keeps stored closures"),
			testMainCase("runtime", "added-class-patch", "AddedClassPatchMain", 0,
				"adding classes and closure environments patches the running module"),
			testMainCase("runtime", "resumed-capture-change-patch", "ResumedCaptureChangePatchMain", 0,
				"a resumed live compiler patches a lambda whose captures changed, and its deletion"),
			testMainCase("runtime", "lambda-renumber-patch", "LambdaRenumberPatchMain", 0,
				"inserting, deleting and reordering lambdas at one anchor patches, and stored closures keep their functions"),
			testMainCase("runtime", "live-signature-patch", "LiveSignaturePatchMain", 0,
				"changed constructor and function signatures patch, and a changed method signature reloads"),
			testMainCase("runtime", "live-caller-patch", "LiveCallerPatchMain", 0,
				"callers of a function whose signature changed call its new code, from files the edit did not touch too"),
			testMainCase("runtime", "live-closure-guard", "LiveClosureGuardMain", 0,
				"stored closures run adapted code, and a patch that would strand them is refused with what holds them"),
			testMainCase("runtime", "direct-call-patch", "DirectCallPatchMain", 0,
				"direct calls in a patchable module follow patches of their callees"),
			testMainCase("runtime", "live-string-constants-patch",
				"LiveStringConstantsPatchMain", 0,
				"live literals are constants and patches add the ones they introduce"),
			testMainCase("runtime", "patch-unwind", "PatchUnwindMain", 0,
				"exception stacks walk through patched code and the frames below it"),
			generatorCase("compiler", "modules", "ModuleMain", "modules.hl", 42,
				"incrementally rebuilt multi-module program executed"),
			testMainCase("runtime", "jit-native-properties", "JitNativePropertiesMain", 0,
				"external native noreturn declarations and ordinary calls preserve live values"),
			generatorCase("runtime", "array-bounds", "ArrayBoundsMain", "array-bounds.hl", null,
				"HashLink array bounds check rejected invalid index"),
		];
	}

	public static function loadPrograms(root:String):Array<ProgramCase> {
		var path = Path.join([root, "tests", "programs", "expected-exits.tsv"]);
		var result = [];
		var seen = new Map<String, Bool>();
		for (line in File.getContent(path).split("\n")) {
			line = StringTools.trim(line);
			if (line == "" || StringTools.startsWith(line, "#"))
				continue;
			var fields = line.split("\t");
			if (fields.length != 2)
				throw new haxe.Exception('Invalid program manifest row: $line');
			var name = fields[0];
			var expectedExit = Std.parseInt(fields[1]);
			if (expectedExit == null)
				throw new haxe.Exception('Invalid expected exit code for $name');
			if (seen.exists(name))
				throw new haxe.Exception('Duplicate program manifest entry: $name');
			seen.set(name, true);
			result.push({name: name, expectedExit: expectedExit});
		}
		validateProgramManifest(root,
			[for (test in result) test.name].concat([for (test in loadWasmOnlyPrograms(root)) test.name]));
		return result;
	}

	/** The rows of tests/programs/wasm-only.tsv, each checked against the scripts it names as running it. */
	public static function loadWasmOnlyPrograms(root:String):Array<WasmOnlyProgram> {
		var result:Array<WasmOnlyProgram> = [];
		for (line in File.getContent(Path.join([root, "tests", "programs", "wasm-only.tsv"])).split("\n")) {
			line = StringTools.trim(line);
			if (line == "" || StringTools.startsWith(line, "#"))
				continue;
			var fields = line.split("\t");
			if (fields.length < 2 || fields.length > 3)
				throw new haxe.Exception('Invalid Wasm-only program row: $line');
			var name = fields[0], mention = new EReg("\\b" + EReg.escape(name) + "\\b", "");
			for (runner in fields[1].split(",")) {
				var path = Path.join([root, runner]);
				if (!FileSystem.exists(path) || !mention.match(File.getContent(path)))
					throw new haxe.Exception('wasm-only.tsv says $runner runs $name, but it does not name it');
			}
			result.push({name: name, roots: fields.length == 3 ? fields[2].split(",") : []});
		}
		return result;
	}

	/** Every program in tests/programs is in exactly one manifest, and every program a manifest names exists. */
	static function validateProgramManifest(root:String, listed:Array<String>):Void {
		var expected = new Map<String, Bool>();
		for (name in listed) {
			if (expected.exists(name + ".hx"))
				throw new haxe.Exception('Program fixture is listed twice: $name');
			expected.set(name + ".hx", true);
		}
		var directory = Path.join([root, "tests", "programs"]);
		for (file in FileSystem.readDirectory(directory))
			if (StringTools.endsWith(file, ".hx") && !expected.exists(file))
				throw new haxe.Exception('Program fixture is in neither expected-exits.tsv nor wasm-only.tsv: $file');
		for (file in expected.keys())
			if (!FileSystem.exists(Path.join([directory, file])))
				throw new haxe.Exception('Program manifest references missing fixture: $file');
	}

	static function generatorCase(suite:String, name:String, main:String, output:String, expectedExit:Null<Int>,
			message:String,
			?arguments:Array<String>):ExecutableCase {
		return {
			suite: suite,
			name: name,
			compile: Generator(main, arguments == null ? ["{output}"] : arguments),
			output: output,
			runtimeArguments: [],
			expectedExit: expectedExit,
			message: message
		};
	}

	/** A case that runs the test main `main`. */
	static function testMainCase(suite:String, name:String, main:String, expectedExit:Int, message:String,
			?runtimeArguments:Array<String>):ExecutableCase {
		return {
			suite: suite,
			name: name,
			compile: TestMain(main),
			output: "test-mains/shared/TestMains.hl",
			runtimeArguments: runtimeArguments == null ? [] : runtimeArguments,
			expectedExit: expectedExit,
			message: message
		};
	}
}
