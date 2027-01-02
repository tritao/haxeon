package compiler.ir.pipeline;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.Ir.IrType;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrProgramIndex;
import compiler.ir.gen.IrGenerator;
import compiler.ir.passes.enums.IrEnumRuntimeSpecializations;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.pipeline.IrRuntimeSurface.IrRuntimeNeeds;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedProgram;

/** What an assembly is for, which decides what it may drop and how it lays classes out. */
enum abstract IrAssemblyMode(Int) {
	/** A build that keeps no running module: it prunes what its entry does not reach. */
	var Plain;

	/** A live build: its module is patched in place, and it can be handed another load's objects. */
	var Live;

	/** The whole program, every function kept (`generate`): for a test or a tool that reads the IR the typer made. */
	var Whole;
}

/**
 * Coordinates complete IR program assembly: delegates declaration lowering to
 * `IrProgramDeclarations`, boot/live/structure-printer synthesis to `IrProgramInitializers`,
 * pipeline execution to `IrPipeline.assembly`, and runtime surface & entry synthesis to
 * `IrRuntimeSurface`.
 */
class IrProgramAssembler {
	/** The enums each function names, read at the runtime surface (`IrEnumRuntimeSpecializations.mentionsAt`). */
	@:processWide("a step's declaration, only ever read")
	public static final RUNTIME_MENTIONS = IrEnumRuntimeSpecializations.mentionsAt("runtime-surface");

	/** What each function needs of the runtime surface (`IrRuntimeNeeds`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final RUNTIME_NEEDS =
		new compiler.ir.reuse.IrContributionKey<IrRuntimeNeeds>("ir-runtime-needs",
		IrRuntimeNeeds.same, IrRuntimeNeeds.write, IrRuntimeNeeds.readStored);

	/** Registers every standard runtime native called by `program.functions` that `program.natives` does not yet declare. */
	public static function ensureRuntimeNatives(program:IrProgram):Void
		IrRuntimeSurface.ensureRuntimeNatives(program);

	/** The function a live build adds to initialize an object's added fields on existing instances. */
	public static inline final LIVE_INITIALIZER:String = "__liveinit";

	/**
	 * The IR of `typed` for `profile`, assembled: generated, then lowered for the target and the other IR passes run. `registered` are the natives the compiler was configured
	 * with (`NativeRegistry.irNatives`), which a build assembles beside the program's own.
	 */
	public static function generate(typed:TypedProgram, declarations:compiler.types.DeclarationIndex,
			profile:TargetProfile,
			?registered:Array<IrNative>):IrProgram {
		var bare = new IrGenerator(ProgramFacts.of(typed)),
			objects = objectsFrom(bare, typed),
			generator = bare.withObjects(objects);
		var functions = [for (fn in typed.functions) generator.generateFunction(fn)];
		// A class only named as a type (an unread static's) keeps its methods as signatures; with no prune here to drop its
		// object, the object names only the methods this program typed. A constructed class has all of them.
		var typedNames = [for (fn in functions) fn.name => true];
		objects = [
			for (object in objects)
				object.methods.length == 0 ? object : compiler.ir.Ir.IrObjectTools.withMethods(object,
				[for (method in object.methods) if (typedNames.exists(method.functionName.name)) method])
		];
		var natives = registered == null ? [] : registered.copy();
		for (native in nativesFrom(generator, typed)) {
			for (existing in natives)
				if (existing.name == native.name)
					throw new InternalError('Native "${native.name}" is declared more than once');
			natives.push(native);
		}
		natives = compiler.ir.passes.objects.IrTypeDescriptors.withoutUncalled(natives, functions);
		functions = compiler.ir.passes.objects.IrTypeDescriptors.withoutUnusedReflection(natives, functions);
		var classOf = compiler.ir.passes.objects.IrTypeDescriptors.ofValues(natives, objects,
			() -> classDeclarations(typed), () -> enumDeclarations(typed), functions,
			() -> enumsFrom(generator, typed));
		if (classOf != null) {
			natives = classOf.natives;
			functions = functions.concat(classOf.functions);
		}
		var resolvers = compiler.ir.passes.objects.IrTypeDescriptors.resolvers(natives,
			enums -> compiler.ir.passes.objects.IrTypeDescriptors.resolvable(declarations, enums));
		if (resolvers != null) {
			natives = resolvers.natives;
			functions = functions.concat(resolvers.functions);
		}
		var descriptors = compiler.ir.passes.objects.IrTypeDescriptors.described(functions,
			name -> compiler.types.TypeDescriptorContents.of(declarations, name), null,
			classOf == null ? null : classOf.declarations);
		// Its arms are the descriptors the program has: made after them, it reads only those.
		var isInstance = compiler.ir.passes.objects.IrTypeDescriptors.isInstance(natives, descriptors,
			name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name), generator.typeTest);
		if (isInstance != null) {
			natives = isInstance.natives;
			functions = functions.concat([isInstance.fn]);
		}
		var enumCreate = compiler.ir.passes.objects.IrTypeDescriptors.enumCreate(natives, descriptors,
			name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name), functions);
		if (enumCreate != null) {
			natives = enumCreate.natives;
			functions = functions.concat([enumCreate.fn]);
		}
		var classCreate = compiler.ir.passes.objects.IrTypeDescriptors.classCreate(natives, descriptors,
			name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name), functions);
		if (classCreate != null) {
			natives = classCreate.natives;
			functions = functions.concat(classCreate.functions);
		}
		return assemble(generator, profile, functions, natives, objects, interfacesFrom(generator, typed),
			enumsFrom(generator, typed),
			staticFieldsFrom(generator, typed, descriptors),
			staticInitializersFrom(generator, typed, null, functions, descriptors),
			null,
			cNativesFrom(generator, typed),
			reflectableObjectsFrom(typed), null, null, Whole);
	}

	/**
	 * `className`'s `IrValueAndArrayLowering.ObservableReadMethod`: records a tracked read of the field with bit `fieldBit`, making
	 * the object's tracking state, sized for its `count` fields, on its first tracked read.
	 */
	static function observableRead(className:String, count:Int):IrFunction {
		var builder = new IrBuilder(),
			receiver = builder.argument("this", Obj(SymbolTable.intern(className))),
			fieldBit = builder.argument("fieldBit", I32),
			sourceType:IrType = Obj(SymbolTable.intern(compiler.core.StdlibNames.OBSERVABLE_SOURCE)),
			state = compiler.ir.gen.IrValueAndArrayLowering.ObservableStateField;
		var source = builder.fieldGet(receiver, state, sourceType),
			create = builder.createBlock(),
			record = builder.createBlock();
		builder.branch(builder.equal(source, builder.constNull(sourceType)), create, record);
		// Each branch records the read with its own source, so no value meets another where they join.
		builder.select(create);
		var created = builder.call(compiler.core.StdlibNames.CREATE_OBSERVABLE_SOURCE, [builder.constInt(count)],
			sourceType);
		builder.fieldSet(receiver, state, created);
		builder.call(compiler.core.StdlibNames.RECORD_OBSERVABLE_READ, [created, fieldBit], Void);
		builder.returnVoid();
		builder.select(record);
		builder.call(compiler.core.StdlibNames.RECORD_OBSERVABLE_READ, [source, fieldBit], Void);
		builder.returnVoid();
		return builder.finish(className + "." + compiler.ir.gen.IrValueAndArrayLowering.ObservableReadMethod, Void,
			Ordinary);
	}

	/** The program of `functions`, generated IR, and the tables, assembled for the target `profile` (`IrPipeline.assembly`). */
	public static function assemble(generator:IrGenerator, profile:TargetProfile, functions:Array<IrFunction>,
			natives:Array<IrNative>, objects:Array<IrObject>, interfaces:Array<IrInterface>, enums:Array<IrEnum>,
			staticFields:Array<IrStaticField>, staticInitializers:Array<IrFunction>, entryPoint:Null<String>,
			cNatives:Array<IrCNative>, reflectableObjects:Array<String>,
			?valueTarget:compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget,
			?exportedFunctions:Array<String>,
			mode:IrAssemblyMode,
			?canonicalObjects:Array<IrObject>, ?options:compiler.CompileOptions,
			?meter:compiler.core.IrPassMeter, ?stageMemos:compiler.ir.reuse.IrStageMemos,
			?classIds:compiler.ir.Ir.IrClassIdState,
			unreachedRuntimeFlags:Int = 0, ?unreachedFastPaths:Array<String>,
			?demandPruned:compiler.core.Symbol.SymbolMap<Bool>):IrProgram {
		var observableHelpers:Array<IrFunction> = [];
		if (!generator.facts.observableFieldBitsById.isEmpty())
			for (object in objects) {
				var count = generator.facts.observableClassFieldCount(object.name);
				if (count == null)
					continue;
				observableHelpers.push(observableRead(object.name, count));
			}
		var fieldHelpers = IrNullableScalarFlow.fieldHelpers(objects, stageMemos);
		var allFunctions:Array<IrFunction> = [];
		allFunctions.reserve(staticInitializers.length + functions.length + observableHelpers.length
			+ fieldHelpers.length);
		for (initializer in staticInitializers)
			allFunctions.push(initializer);
		for (fn in functions)
			allFunctions.push(fn);
		for (helper in observableHelpers)
			allFunctions.push(helper);
		for (helper in fieldHelpers)
			allFunctions.push(helper);
		var capabilities = TargetCapabilities.of(profile, valueTarget);
		// Wasm returns a split nullable scalar result as a pair value (`IrNullableScalarFlow.ValuePair`), a value without a native
		// layout: its own canonical layout.
		if (capabilities.usesNullableValuePairs) {
			objects = objects.concat(IrNullableScalarFlow.RESULT_OBJECTS);
			if (canonicalObjects != null)
				canonicalObjects = canonicalObjects.concat(IrNullableScalarFlow.RESULT_OBJECTS);
		}
		var context = IrPipelineContext.forCapabilities(capabilities);
		if (options != null)
			context.options = options;
		context.meter = meter;
		context.stageMemos = stageMemos;
		context.classIds = classIds;
		context.entryPoint = entryPoint;
		context.staticInitializers = staticInitializers;
		context.exportedFunctions = exportedFunctions;
		context.canonicalObjects = canonicalObjects;
		// Every build with an entry prunes from it (plain HashLink, live HashLink, Wasm32 and Wasm GC); a live HashLink layout
		// keeps the methods the classes declare (`declaredMethods`). A whole program keeps every function.
		var livePatching = mode == Live,
			pruneFromEntry = mode != Whole,
			declaredMethods = livePatching && capabilities.retainsLiveObjects;
		context.livePatching = livePatching;
		context.walkFromEntry = pruneFromEntry;
		context.pruneFromEntry = pruneFromEntry;
		context.declaredMethods = declaredMethods;
		context.unreachedRuntimeFlags = unreachedRuntimeFlags;
		if (unreachedFastPaths != null && unreachedFastPaths.length > 0)
			context.unreachedFastPaths = unreachedFastPaths;
		context.demandPruned = demandPruned;
		// What a plain build's prune keeps (docs/design/REACHABILITY_WALK.md): the roots are the entry function, the initializers `__init` runs and the
		// exported functions.
		var pruneRoots = entryPoint == null ? ["main", "Main.main"] : [entryPoint];
		for (initializer in staticInitializers)
			pruneRoots.push(initializer.name);
		if (exportedFunctions != null)
			for (name in exportedFunctions)
				pruneRoots.push(name);
		// The runtime-failure hook (ADR 0033). HashLink's entry installs it (`IrRuntimeSurface.synthesizeEntry`), so every failed
		// check throws through it. A Wasm check calls `raise` itself: the prune keeps it, as lowering may yet write a check, and
		// the backend's own walk keeps it only for a program with a check that can fail (`IrReachability.mayFailCheck`).
		pruneRoots.push(StdlibNames.RUNTIME_ERROR_RAISE);
		if (capabilities.installsRuntimeFailureHook)
			pruneRoots.push(StdlibNames.RUNTIME_ERROR_INSTALL);
		context.pruneRoots = pruneRoots;
		// The passes and their order are `IrPipeline.assembly`; its `runtime-surface` stage is `finish`.
		var input = new IrAssembly(generator, allFunctions, natives, objects, interfaces, enums, staticFields, cNatives,
			reflectableObjects);
		var memos = context.stageMemos;
		IrProgramIndex.ofAssembly(input).keptIn(memos == null ? null : memos.indexTables);
		// Clear local references so this frame does not pin the pre-assembly function list across all assembly stages.
		allFunctions = [];
		functions = [];
		staticInitializers = [];
		var assembled = IrPipeline.assembly.run(input, context).program;
		if (assembled == null)
			throw new InternalError("IR assembly did not finish the program");
		return assembled;
	}

	/**
	 * The runtime surface of an assembled program (the `runtime-surface` stage of `IrPipeline.assembly`).
	 */
	public static function finish(assembly:IrAssembly, context:IrPipelineContext):IrProgram
		return IrRuntimeSurface.finish(assembly, context);

	/** Add the concrete storage operations required by dynamic array views. */
	public static function ensureArrayRuntime(program:IrProgram, needsTypedRefArrayRuntime:Bool,
			needsArrayCastRuntime:Bool, needsAnyArrayRuntime:Bool):Void
		IrRuntimeSurface.ensureArrayRuntime(program, needsTypedRefArrayRuntime, needsArrayCastRuntime,
			needsAnyArrayRuntime);

	// --- Declaration lowering (delegated to `IrProgramDeclarations`) ---

	public static function classDeclarations(typed:TypedProgram):Map<String, String>
		return IrProgramDeclarations.classDeclarations(typed);

	public static function enumDeclarations(typed:TypedProgram):Map<String, String>
		return IrProgramDeclarations.enumDeclarations(typed);

	public static function reflectableObjectsFrom(typed:TypedProgram,
			?kept:Array<compiler.types.TypedAst.TypedAnonymous>):Array<String>
		return IrProgramDeclarations.reflectableObjectsFrom(typed, kept);

	public static function nativesFrom(generator:IrGenerator, typed:TypedProgram):Array<IrNative>
		return IrProgramDeclarations.nativesFrom(generator, typed);

	public static function cNativesFrom(generator:IrGenerator, typed:TypedProgram):Array<IrCNative>
		return IrProgramDeclarations.cNativesFrom(generator, typed);

	public static function enumsFrom(generator:IrGenerator, typed:TypedProgram):Array<IrEnum>
		return IrProgramDeclarations.enumsFrom(generator, typed);

	public static function interfacesFrom(generator:IrGenerator, typed:TypedProgram):Array<IrInterface>
		return IrProgramDeclarations.interfacesFrom(generator, typed);

	public static function objectsFrom(generator:IrGenerator, typed:TypedProgram, ?layoutTarget:String,
			canonicalValuesOnly:Bool = false, printsStructures:Bool = false):Array<IrObject>
		return IrProgramDeclarations.objectsFrom(generator, typed, layoutTarget, canonicalValuesOnly,
			printsStructures);

	public static function classesByName(typed:TypedProgram):Map<String, compiler.types.TypedAst.TypedClass>
		return IrProgramDeclarations.classesByName(typed);

	public static function classObject(generator:IrGenerator, classDecl:compiler.types.TypedAst.TypedClass,
			classNamed:(String) -> Null<compiler.types.TypedAst.TypedClass>, abiTarget:String):IrObject
		return IrProgramDeclarations.classObject(generator, classDecl, classNamed, abiTarget);

	public static function classLookup(typed:TypedProgram):(String) -> Null<compiler.types.TypedAst.TypedClass>
		return IrProgramDeclarations.classLookup(typed);

	public static function closureObjectsFrom(generator:IrGenerator,
			plan:compiler.types.TypedAst.TypedClosurePlan):Array<IrObject>
		return IrProgramDeclarations.closureObjectsFrom(generator, plan);

	public static function structureObject(generator:IrGenerator, anonymous:compiler.types.TypedAst.TypedAnonymous,
			printsStructures:Bool, abiTarget:String):IrObject
		return IrProgramDeclarations.structureObject(generator, anonymous, printsStructures, abiTarget);

	public static function matchesCanonicalLayout(classDecl:compiler.types.TypedAst.TypedClass, target:String):Bool
		return IrProgramDeclarations.matchesCanonicalLayout(classDecl, target);

	public static function declaredType(generator:IrGenerator, type:CompilerType, target:String):IrType
		return IrProgramDeclarations.declaredType(generator, type, target);

	public static function hasPhysicalStorage(field:compiler.types.TypedAst.TypedField):Bool
		return IrProgramDeclarations.hasPhysicalStorage(field);

	public static function staticFieldsFrom(generator:IrGenerator, typed:TypedProgram,
			descriptors:Array<compiler.types.TypeDescriptorContents>):Array<IrStaticField>
		return IrProgramDeclarations.staticFieldsFrom(generator, typed, descriptors);

	// --- Boot, live-migration & structure-printer synthesis (delegated to `IrProgramInitializers`) ---

	public static function staticInitializersFrom(generator:IrGenerator, typed:TypedProgram,
			classOrder:Null<Array<String>>,
			program:Array<IrFunction>, descriptors:Array<compiler.types.TypeDescriptorContents>,
			?warnings:Array<compiler.core.Diagnostic>,
			?references:(IrFunction) -> StaticInitializationOrder.IrStaticReferences,
			?generated:(String, Array<TypedClass>, Array<compiler.types.TypedAst.TypedField>,
		() -> IrFunction) -> IrFunction,
			?column:IrFunctionIndex.IrFunctionColumn, ?kept:StaticInitializationOrder.StaticInitializationKept,
			checks:Bool = false,
			?typeDescriptors:compiler.ir.passes.objects.IrTypeDescriptors.IrTypeDescriptorsKept,
			?prebuiltProbes:compiler.core.Symbol.SymbolMap<IrFunction>):Array<IrFunction>
		return IrProgramInitializers.staticInitializersFrom(generator, typed, classOrder, program, descriptors,
			warnings, references, generated, column, kept, checks, typeDescriptors, prebuiltProbes);

	public static function liveInitializersFrom(generator:IrGenerator, typed:TypedProgram, published:(String) -> Bool,
			publishedField:(String, String) -> Bool):Array<IrFunction>
		return IrProgramInitializers.liveInitializersFrom(generator, typed, published, publishedField);

	public static inline function anonymousStringName(name:String):String
		return IrProgramInitializers.anonymousStringName(name);

	public static function anonymousString(generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous):IrFunction
		return IrProgramInitializers.anonymousString(generator, anonymous);
}
