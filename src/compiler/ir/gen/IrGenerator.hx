package compiler.ir.gen;

import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.pipeline.ProgramFacts;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;

typedef CleanupRegion = {
	final typedBody:TypedBody;
	final stmtsStart:Int;
	final stmtsCount:Int;
	final span:compiler.core.Source.SourceSpan;
	final trapDepth:Int;
	final loopDepth:Int;
	final scopedDisposal:Bool;
}

/** What generating one function keeps while it goes: the open cleanup regions, the optional places its locals name, and the counters that keep its temporaries apart. */
private class FunctionScratch {
	static final EMPTY_STRINGS:compiler.core.ReadOnlyMap<String, String> = new Map();
	static final EMPTY_CELLS:compiler.core.ReadOnlyMap<TypedLocal, String> = new Map();

	public var cleanupRegions:Array<CleanupRegion> = [];
	public var catchLocals:Array<TypedLocal> = [];
	public var loweringScopedDisposal = false;
	public final bodyLocalOptionalPlaces =
		new runtime.ObjectMap<TypedLocal, compiler.ir.gen.IrBodyLowering.BodyOptionalFieldPlace>();
	public var hasOptionalPlaces = false;

	/** The receivers of compound assignments that stand for memory a `RawPtr` points to. */
	public final bodyLocalFlatPlaces =
		new runtime.ObjectMap<TypedLocal, compiler.ir.gen.IrBodyPlaceLowering.BodyFlatProjection>();
	public var hasFlatPlaces = false;
	public var arrayValuePlaceSerial = 0;

	public var observableAccessSerial = 0;
	public var observableConstructorInitialization:Bool;
	public var strictNullSafety:Bool = false;
	public var valueConstructor:Null<String>;

	/** The statements of a constructor that store what its new object already holds (`IrGenerator.zeroStores`). */
	public var zeroStores:Null<Map<Int, Bool>> = null;

	/** The function's locals kept in a cell, and its captures that are cells, with the cell's class (`TypedFunction`). */
	public var cells:compiler.core.ReadOnlyMap<TypedLocal, String> = EMPTY_CELLS;

	public var cellCaptures:compiler.core.ReadOnlyMap<String, String> = EMPTY_STRINGS;

	/** The locals derived from another local (its cell, a tuple subject's elements), one object per local and spelling. */
	final derivedLocals = new runtime.ObjectMap<TypedLocal, Map<String, TypedLocal>>();
	var hasDerivedLocals = false;

	public function new(isConstructor:Bool)
		observableConstructorInitialization = isConstructor;

	/** Resets every scratch field for the next top-level function without reallocating the scratch object or maps. */
	public function reset(isConstructor:Bool):Void {
		cleanupRegions.truncate(0);
		catchLocals.truncate(0);
		loweringScopedDisposal = false;
		if (hasOptionalPlaces) {
			bodyLocalOptionalPlaces.clear();
			hasOptionalPlaces = false;
		}
		if (hasFlatPlaces) {
			bodyLocalFlatPlaces.clear();
			hasFlatPlaces = false;
		}
		arrayValuePlaceSerial = 0;
		observableAccessSerial = 0;
		observableConstructorInitialization = isConstructor;
		strictNullSafety = false;
		valueConstructor = null;
		zeroStores = null;
		cells = EMPTY_CELLS;
		cellCaptures = EMPTY_STRINGS;
		if (hasDerivedLocals) {
			derivedLocals.clear();
			hasDerivedLocals = false;
		}
	}

	/** Releases references held by the scratch after a top-level function finishes. */
	public function release():Void {
		cleanupRegions.truncate(0);
		catchLocals.truncate(0);
		valueConstructor = null;
		zeroStores = null;
		cells = EMPTY_CELLS;
		cellCaptures = EMPTY_STRINGS;
		if (hasOptionalPlaces) {
			bodyLocalOptionalPlaces.clear();
			hasOptionalPlaces = false;
		}
		if (hasFlatPlaces) {
			bodyLocalFlatPlaces.clear();
			hasFlatPlaces = false;
		}
		if (hasDerivedLocals) {
			derivedLocals.clear();
			hasDerivedLocals = false;
		}
	}

	/** The local spelt `text` that `base` derives, the same object each time it is asked for. */
	public function derivedLocal(base:TypedLocal, text:String):TypedLocal {
		var derived = derivedLocals.get(base);
		if (derived == null) {
			derivedLocals.set(base, derived = []);
			hasDerivedLocals = true;
		}
		var local = derived.get(text);
		if (local == null)
			derived.set(text, local = new TypedLocal(text));
		return local;
	}

	/** The local holding `local`'s cell, when `local` is kept in one (`cells`). */
	public inline function cellLocal(local:TypedLocal):TypedLocal
		return derivedLocal(local, '$' + 'cell:${local.text}');
}

/**
 * Lowers typed syntax to SSA IR; `IrBuilder` turns the reads and writes of locals into SSA values (`DIRECT_SSA.md`).
 * The IR is the same for every target (ADR 0003 layer 4): the generator reads no `TargetProfile`, and what a target makes of an
 * operation is the target lowering's (`IrTargetLowering`), the first stage of the IR passes.
 * When lowering control flow, a block whose predecessors are not all known when it is selected (loop headers, continue
 * targets, do-while bodies, shared case bodies) must come from `createOpenBlock` and be sealed when its last edge is in;
 * a missed one is an internal error, a crash for users rather than a miscompile.
 */
@:allow(compiler.ir.gen)
class IrGenerator {
	public final facts:ProgramFacts;
	/** The same nominal class test as TypeRelations.isValueClass for map storage and owner lookup. */
	final mapValueClass:(CompilerType) -> Bool;

	/** True on `workerClone()` instances, which own a lazy per-worker scratch released cleanly on the main thread. */
	var isWorker = false;

	/** Per-worker reusable `IrBuilderScratch`, allocated lazily on first function and dropped in `releaseScratch`. */
	var workerBuilderScratch:Null<IrBuilderScratch> = null;

	/** What `edgesOf` reads functions into. */
	final edgesScratch = compiler.ir.analysis.IrEdges.scratch();

	/** The lexical loop targets of the function being lowered, innermost last. */
	final loopContexts:Array<IrLoopContext> = [];

	/**
	 * The program's objects by name, and those with a selected native layout (flat records copied as RawPtr aggregates); see
	 * `withObjects`. A function's field accesses read its classes' layouts from them (`IrBuilder.fieldGet`).
	 */
	var inlineValueObjects = new SymbolMap<IrObject>();
	var inlineValueTable:IrObjectTable = IrObjectTable.ofSymbolMap(new SymbolMap<IrObject>());

	var flatValueObjects = new SymbolMap<IrObject>();

	/**
	 * The owner `facts.genericOwnerAliases` names for each type, by type: generation asks per map operation and per type it lowers.
	 * The generator's own, so the facts stay read-only while functions are lowered (ADR 0036).
	 */
	var ownerAliases = new compiler.semantic.SemanticTypeMap<KnownOwner>();

	/** The state of the function being generated; a fresh one per function (see `generateBody`). */
	var scratch = new FunctionScratch(false);

	/** Whether lowering records the facts it reads (`reads`), for a session that keeps what it makes. */
	var recordsReads = false;

	/**
	 * The program's facts lowering read since `takeReads` (`compiler.compilation.LoweringFacts`), null for none or when the generator
	 * records none: what is made from them reads those facts.
	 */
	var reads:Null<LoweringReads> = null;

	/** Records the facts lowering reads from here on, for a session that keeps what it makes. */
	public function recordReads():Void
		recordsReads = true;

	/** The facts lowering read since the last call, null for none; recording goes on from none. */
	public function takeReads():Null<LoweringReads> {
		var taken = reads;
		reads = null;
		return taken;
	}

	function readsNow():LoweringReads {
		var current = reads;
		if (current == null) {
			current = new LoweringReads();
			reads = current;
		}
		return current;
	}

	inline function isOpenStructure(name:String):Bool {
		if (recordsReads)
			readsNow().readShape(name);
		return facts.isOpenStructure(name);
	}

	/** A worker-local clone sharing read-only `facts` and object maps with fresh per-worker scratch. */
	public function workerClone():IrGenerator {
		var clone = new IrGenerator(facts);
		clone.isWorker = true;
		clone.inlineValueObjects = inlineValueObjects;
		clone.inlineValueTable = inlineValueTable;
		clone.flatValueObjects = flatValueObjects;
		clone.recordsReads = recordsReads;
		return clone;
	}

	/** What a reachability walk follows of `fn`, a function this generator made, for the walk to keep until it reaches it. */
	public function edgesOf(fn:IrFunction):compiler.ir.analysis.IrEdges
		return compiler.ir.analysis.IrEdges.copyOfTypes(fn, edgesScratch);

	/** Releases ephemeral lowering scratch once all functions have been generated; `facts` stay intact. */
	public function releaseScratch():Void {
		workerBuilderScratch = null;
		reusableScratch.release();
		scratch = reusableScratch;
		ownerAliases = new compiler.semantic.SemanticTypeMap<KnownOwner>();
		if (!isWorker)
			IrBuilderScratch.releaseThreadScratch();
	}

	/** A generator for a typed program, for callers that need one outside a build (tests, tools). */
	public static function forProgram(typed:TypedProgram):IrGenerator
		return new IrGenerator(ProgramFacts.of(typed));

	/** A generator for one build: the facts of its program. */
	public function new(facts:ProgramFacts, ?objects:Array<IrObject>) {
		this.facts = facts;
		mapValueClass = type -> switch type {
			case TInstance(NominalKind.Class, name, _): facts.valueClassIds.exists(name.symbol);
			default: false;
		};
		if (objects != null)
			add(objects);
	}

	inline function inlineValueObject(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : inlineValueObjects.get(id);
	}

	inline function flatValueObject(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : flatValueObjects.get(id);
	}

	inline function hasFlatValueObject(name:String):Bool {
		var id = SymbolTable.known(name);
		return !id.isNone() && flatValueObjects.exists(id);
	}

	function add(objects:Array<IrObject>):Void {
		for (object in objects) {
			var id = SymbolTable.intern(object.name);
			inlineValueObjects.set(id, object);
			if (object.isValue && object.nativeLayout != null)
				flatValueObjects.set(id, object);
		}
		inlineValueTable = IrObjectTable.ofSymbolMap(inlineValueObjects);
	}

	/**
	 * The same generator once the program's objects are known. Generating the objects (`IrProgramAssembler.objectsFrom`) needs a
	 * generator that has none yet; generating functions reads them, as input. Generation creates no objects of its own.
	 */
	public function withObjects(objects:Array<IrObject>):IrGenerator {
		var result = new IrGenerator(facts, objects);
		result.recordsReads = recordsReads;
		return result;
	}

	/**
	 * Builds the immutable object lookup tables (`inlineValueObjects`, `flatValueObjects`, `inlineValueTable`) once for a
	 * published object list so warm builds can bind them in O(1) via `withPreindexedObjects`.
	 */
	public static function indexObjects(objects:Array<IrObject>):{
		inlineValueObjects:SymbolMap<IrObject>,
		flatValueObjects:SymbolMap<IrObject>,
		inlineValueTable:IrObjectTable
	} {
		var inlineMap = new SymbolMap<IrObject>(), flatMap = new SymbolMap<IrObject>();
		for (object in objects) {
			var id = SymbolTable.intern(object.name);
			inlineMap.set(id, object);
			if (object.isValue && object.nativeLayout != null)
				flatMap.set(id, object);
		}
		return {
			inlineValueObjects: inlineMap,
			flatValueObjects: flatMap,
			inlineValueTable: IrObjectTable.ofSymbolMap(inlineMap)
		};
	}

	/** The same generator bound to pre-indexed read-only object maps (`indexObjects`), avoiding O(objects) rebuilds on warm edits. */
	public function withPreindexedObjects(inlineObjects:SymbolMap<IrObject>, flatObjects:SymbolMap<IrObject>,
			table:IrObjectTable):IrGenerator {
		var result = new IrGenerator(facts);
		result.inlineValueObjects = inlineObjects;
		result.flatValueObjects = flatObjects;
		result.inlineValueTable = table;
		result.recordsReads = recordsReads;
		return result;
	}

	/** The specialized owner the program's generic owner aliases name for `type`, spelling each distinct type once. */
	function ownerAlias(type:CompilerType):Null<String> {
		var known = ownerAliases.get(type);
		if (known == null) {
			var signature = compiler.semantic.SemanticSignature.type(type);
			known = new KnownOwner(signature, facts.genericOwnerAliases.get(signature));
			ownerAliases.set(type, known);
		}
		if (recordsReads)
			readsNow().readOwner(known.signature);
		return known.owner;
	}

	/** The same generator with `objects` known besides its own: those a build makes once it has pruned (`publishKeptStructures`). */
	public function withObjectsAdded(objects:Array<IrObject>):IrGenerator {
		var result = new IrGenerator(facts);
		result.recordsReads = recordsReads;
		for (id => object in inlineValueObjects)
			result.inlineValueObjects.set(id, object);
		for (id => object in flatValueObjects)
			result.flatValueObjects.set(id, object);
		result.inlineValueTable = IrObjectTable.ofSymbolMap(result.inlineValueObjects);
		result.add(objects);
		return result;
	}

	/** Field bit in the flattened, declaration-ordered observable layout. */
	public function observableFieldBit(type:CompilerType, fieldName:String):Null<Int> {
		var className = switch type {
			case TInstance(NominalKind.Class, name, _): name;
			default: return null;
		};
		if (recordsReads)
			readsNow().readLayout(className.name);
		var fields = facts.observableFieldBitsById.get(className.symbol);
		if (fields == null)
			return null;
		var fid = compiler.core.Symbol.SymbolTable.known(fieldName);
		return fid.isNone() ? null : fields.get(fid);
	}

	/**
	 * The hidden fields (`ProgramFacts.elementsField`) an instance of `type`, whose class is `className`, is made with, each with
	 * the element type its type arguments give the array beside it. One they do not say, as in code shared by every `T`, or whose
	 * array takes any elements, is left out, and the field stays null.
	 */
	public function erasedArrayElements(type:CompilerType, className:String):Array<{field:String, element:IrType}> {
		var arrays = erasedArraysOf(className), result:Array<{field:String, element:IrType}> = [];
		if (arrays == null)
			return result;
		var arguments = switch type {
			case TInstance(NominalKind.Class, _, arguments): arguments;
			default: [];
		};
		var substitutions:Map<String, CompilerType> = [
			for (index in 0...arrays.parameters.length)
				if (index < arguments.length) arrays.parameters[index] => arguments[index]
		];
		for (array in arrays.fields) {
			var declared = compiler.types.typing.GenericElaboration.substitute(array.element, null, substitutions);
			if (mentionsTypeParameter(declared))
				continue;
			var element = lowerArrayElement(declared);
			if (compiler.ir.passes.IrTargetLowering.isCheckedArray(Array(element)))
				result.push({field: ProgramFacts.elementsField(array.name), element: element});
		}
		return result;
	}

	/** The erased arrays of class `className` (`ProgramFacts.erasedArraysOf`), which what is generated now reads. */
	public function erasedArraysOf(className:String):Null<compiler.ir.pipeline.ProgramFacts.ErasedArrays> {
		if (recordsReads)
			readsNow().readLayout(className);
		return facts.erasedArraysOf(className);
	}

	/** Whether the element type `type`, or that of the arrays it is, is a type parameter. */
	static function mentionsTypeParameter(type:CompilerType):Bool
		return switch type {
			case TTypeParameter(_, _): true;
			case TArray(element) | TNullable(element): mentionsTypeParameter(element);
			default: false;
		};

	inline function usesDeclaredEquality(type:CompilerType):Bool
		return IrTypeLowering.usesDeclaredEquality(this, type);

	inline function isValueClassType(type:CompilerType):Bool
		return IrTypeLowering.isValueClassType(this, type);

	inline function isUpcast(source:IrType, target:IrType):Bool
		return IrTypeLowering.isUpcast(this, source, target);

	/** The part of `value` after its last dot, or all of it when it has none. */
	static function lastSegment(value:String):String {
		var dot = value.findLast(".");
		return dot == null ? value : value.slice(value.indexAfter(dot));
	}

	static function retentionOf(fn:TypedFunction):compiler.ir.IrFunction.IrRetention
		return fn.isExposed == true ? Expose : fn.isKept == true ? Keep : Reachable;

	function kindOf(fn:TypedFunction):compiler.ir.IrFunction.IrFunctionKind
		return switch fn.role {
			case UserFunction: Ordinary;
			case GenericFunction:
				var generic = fn.origin;
				if (generic == null)
					throw new InternalError('Generic specialization ${fn.name} names no generic function');
				GenericSpecialization(generic);
			case LambdaFunction: SourceLambda;
			case IterationFunction: IterationAdapter;
			case OtherFunction: GeneratedHelper;
			case DefaultArgumentsFunction: DefaultArgumentsEntry;
			// Two source types can lower to one IR type (every Int-like hash key is i32), so the semantic type stays in the row as detail.
			case ProviderFunction(type, operation):
				switch lowerType(type) {
					// The enum equality helpers keep the structured role the tag-storage passes read.
					case Enum(_) if (operation == ProviderOperation.Equals
						|| operation == ProviderOperation.ReflectEquals): EnumEquality(operation
						== ProviderOperation.ReflectEquals);
					case lowered: Provider(lowered,
						ProviderOperations.detailed(operation, compiler.semantic.SemanticSignature.type(type)));
				}
		};

	/**
	 * The provider row `(subject, operation)` that `fn` serves, derived from `fn.role` without lowering `fn`'s body; null when
	 * `fn` is not a provider function.
	 */
	public function providerRowOf(fn:TypedFunction):Null<{subject:IrType, operation:String}>
		return switch fn.role {
			case ProviderFunction(type, operation):
				var lowered = lowerType(type);
				switch lowered {
					case Enum(_) if (operation == ProviderOperation.Equals
						|| operation == ProviderOperation.ReflectEquals):
						{subject: lowered, operation: operation};
					default:
						{
							subject: lowered,
							operation: ProviderOperations.detailed(operation,
								compiler.semantic.SemanticSignature.type(type))
						};
				}
			default: null;
		};

	/**
	 * Lowers only `fn`'s declaration (name, kind, retention, argument types, result type, non-null mask) with a single
	 * `Unreachable` terminator, without lowering its `TypedBody`: used for declaration-only methods and unreached live-layout
	 * stubs during on-demand IR generation.
	 */
	public function generateDeclarationStub(fn:TypedFunction):IrFunction {
		var owner = fn.physicalOwner == null ? fn.owner : fn.physicalOwner,
			isValueCtor = fn.isConstructor && owner != null && facts.isValueClass(owner),
			builder = new IrBuilder(),
			nonNullMask = fn.isNoGc == true ? compiler.ir.IrBody.NO_GC : 0,
			strictFn = fn.isNullSafe == true,
			argIndex = 0;
		if (!isValueCtor && fn.owner != null && !fn.isStatic) {
			builder.argument("this", Obj(SymbolTable.intern(fn.physicalOwner == null ? fn.owner : fn.physicalOwner)));
			argIndex = 1;
		}
		for (argument in fn.arguments) {
			var type = lowerType(argument.type);
			if (type.match(Void))
				continue;
			builder.argument(argument.local.text, type);
			if (strictFn && fn.isExposed != true && argument.filledByCallee != true
				&& argIndex < compiler.ir.IrBody.MASKED_ARGUMENTS
				&& !compiler.types.typing.NullSafety.acceptsNull(argument.type)
				&& compiler.ir.pipeline.IrProgramDeclarations.isNonNullReferenceIrType(type))
				nonNullMask |= 1 << (argIndex + 1);
			argIndex++;
		}
		if (isUnchecked(fn))
			nonNullMask |= compiler.ir.IrBody.UNCHECKED;
		builder.unreachable();
		var resultType = isValueCtor && owner != null ? Obj(SymbolTable.intern(owner)) : lowerResult(fn.result);
		if (strictFn && !fn.isConstructor
			&& !compiler.types.typing.NullSafety.acceptsNull(fn.result)
			&& compiler.ir.pipeline.IrProgramDeclarations.isNonNullReferenceIrType(resultType))
			nonNullMask |= compiler.ir.IrBody.NON_NULL_RETURN;
		if (fn.isInline == compiler.types.TypedAst.InlineRequest.Never)
			nonNullMask |= compiler.ir.IrBody.NO_INLINE;
		return builder.finish(fn.name, resultType, kindOf(fn), null, false, retentionOf(fn), nonNullMask);
	}

	/**
	 * Whether `fn`'s body is not null-checked (`IrBody.UNCHECKED`). A specialization of a generic is not counted: one of a
	 * strict generic of another module is typed unchecked too, and would say nothing of where a null can come from.
	 */
	static function isUnchecked(fn:TypedFunction):Bool
		return fn.isNullSafe == false && !fn.name.contains("$generic:");

	public function generateFunction(fn:TypedFunction):IrFunction {
		try {
			return generateBody(fn, kindOf(fn), retentionOf(fn));
		} catch (error:InternalError) {
			throw new InternalError('IR generation failed for ${fn.name}: ${error.message}', error.span);
		}
	}

	/**
	 * Every function is generated with scratch state of its own (`FunctionScratch`): its IR must not depend on how many functions were
	 * generated before it, or a function generated again would never equal its earlier IR.
	 */
	/** Per-function scratch reused across top-level `generateBody` calls; nested calls allocate their own. */
	final reusableScratch = new FunctionScratch(false);

	var reusableScratchInUse = false;

	function generateBody(fn:TypedFunction, kind:compiler.ir.IrFunction.IrFunctionKind,
			retention:compiler.ir.IrFunction.IrRetention):IrFunction {
		var outer = scratch,
			usingReusable = !reusableScratchInUse;
		if (usingReusable) {
			reusableScratchInUse = true;
			reusableScratch.reset(fn.isConstructor);
			scratch = reusableScratch;
		} else
			scratch = new FunctionScratch(fn.isConstructor);
		var owner = fn.physicalOwner == null ? fn.owner : fn.physicalOwner;
		if (fn.isConstructor && owner != null && facts.isValueClass(owner))
			scratch.valueConstructor = owner;
		scratch.cells = fn.cells;
		scratch.cellCaptures = fn.cellCaptures;
		scratch.strictNullSafety = fn.isNullSafe == true;
		try {
			var body = generateFunctionBody(fn, kind, retention);
			scratch = outer;
			if (usingReusable) {
				reusableScratch.release();
				reusableScratchInUse = false;
			}
			return body;
		} catch (error:Exception) {
			scratch = outer;
			if (usingReusable) {
				reusableScratch.release();
				reusableScratchInUse = false;
			}
			throw error;
		}
	}

	function generateFunctionBody(fn:TypedFunction, kind:compiler.ir.IrFunction.IrFunctionKind,
			retention:compiler.ir.IrFunction.IrRetention):IrFunction {
		if (isWorker) {
			var builderScratch = workerBuilderScratch;
			if (builderScratch == null) {
				builderScratch = new IrBuilderScratch();
				workerBuilderScratch = builderScratch;
			}
			return generateFunctionBodyWith(fn, kind, retention, builderScratch);
		}
		var builderScratch = IrBuilderScratch.acquire();
		try {
			var built = generateFunctionBodyWith(fn, kind, retention, builderScratch);
			IrBuilderScratch.release(builderScratch);
			return built;
		} catch (error:Exception) {
			IrBuilderScratch.release(builderScratch);
			throw error;
		}
	}

	function generateFunctionBodyWith(fn:TypedFunction, kind:compiler.ir.IrFunction.IrFunctionKind,
			retention:compiler.ir.IrFunction.IrRetention, builderScratch:IrBuilderScratch):IrFunction {
		var builder = new IrBuilder(builderScratch, inlineValueTable, true), localTypes = builder.localTypes();
		loopContexts.truncate(0);
		// Arguments are defined at entry, before anything the body emits.
		var receiverType = implicitReceiverType(fn),
			hasCells = !compiler.core.Maps.isEmpty(fn.cells),
			passed:Null<Array<TypedLocal>> = hasCells ? [] : null,
			nonNullMask = fn.isNoGc == true ? compiler.ir.IrBody.NO_GC : 0,
			strictFn = fn.isNullSafe == true,
			argIndex = 0;
		if (receiverType != null) {
			localTypes.set(TypedLocal.RECEIVER, receiverType);
			builder.localArgument(TypedLocal.RECEIVER, receiverType);
			argIndex = 1;
		}
		var units:Null<Array<TypedLocal>> = null;
		for (argument in fn.arguments) {
			var type = lowerType(argument.type), local = argument.local;
			localTypes.set(local, type);
			builder.debugLocal(local, fn.span, fn.span.end);
			// A `Void` parameter takes no argument (`VoidArguments`): the body reads it as the unit value.
			if (type.match(Void)) {
				if (units == null)
					units = [];
				units.push(local);
			} else {
				builder.localArgument(local, type);
				if (strictFn && fn.isExposed != true && argument.filledByCallee != true
					&& argIndex < compiler.ir.IrBody.MASKED_ARGUMENTS
					&& !compiler.types.typing.NullSafety.acceptsNull(argument.type)
					&& compiler.ir.pipeline.IrProgramDeclarations.isNonNullReferenceIrType(type))
					nonNullMask |= 1 << (argIndex + 1);
				argIndex++;
				if (passed != null)
					passed.push(local);
			}
		}
		if (units != null)
			for (local in units)
				builder.store(local, builder.constVoid());
		var valueConstructor = scratch.valueConstructor;
		if (valueConstructor != null) {
			var valueType:IrType = Obj(SymbolTable.intern(valueConstructor));
			localTypes.set(TypedLocal.RECEIVER, valueType);
			builder.store(TypedLocal.RECEIVER, builder.valueInit(valueConstructor));
		}
		if (passed != null)
			for (local => cellClass in fn.cells)
				if (passed.contains(local)) {
					var cell = builder.newObject(cellClass);
					localTypes.set(scratch.cellLocal(local), Obj(SymbolTable.intern(cellClass)));
					builder.fieldSet(cell, "value",
						builder.load(local, localType(localTypes, local, "Cell argument without a type")));
					builder.store(scratch.cellLocal(local), cell);
				}
		var body = fn.body;
		if (body != null) {
			var owner = fn.owner;
			if (fn.isConstructor && owner != null && scratch.valueConstructor == null)
				scratch.zeroStores = zeroStores(body, owner, fn.physicalOwner);
			IrBodyLowering.lowerRoot(this, body, builder, localTypes, fn.span.end);
		}
		if (!builder.isTerminated()) {
			if (scratch.valueConstructor != null)
				builder.returnValue(builder.load(TypedLocal.RECEIVER,
					Obj(SymbolTable.intern(scratch.valueConstructor))));
			else if ((switch (lowerType(fn.result)) {
				case Void: true;
				default: false;
			}))
				builder.returnVoid();
			else
				throw new InternalError('Function ${fn.name} does not return on every path');
		}
		var resultType = scratch.valueConstructor == null
			? lowerResult(fn.result) : Obj(SymbolTable.intern(scratch.valueConstructor));
		if (strictFn && !fn.isConstructor
			&& !compiler.types.typing.NullSafety.acceptsNull(fn.result)
			&& compiler.ir.pipeline.IrProgramDeclarations.isNonNullReferenceIrType(resultType))
			nonNullMask |= compiler.ir.IrBody.NON_NULL_RETURN;
		if (isUnchecked(fn))
			nonNullMask |= compiler.ir.IrBody.UNCHECKED;
		if (fn.isInline == compiler.types.TypedAst.InlineRequest.Never)
			nonNullMask |= compiler.ir.IrBody.NO_INLINE;
		return builder.finish(fn.name, resultType, kind, null,
			fn.isInline == compiler.types.TypedAst.InlineRequest.Inline,
			retention, nonNullMask);
	}

	/**
	 * The statements of a constructor of `owner` that store 0, 0.0 or false in a field of the new object, which its allocation
	 * holds already, or null for none: among the stores of literals to `this` that start the body (the field initializers, and
	 * what the body assigns before anything else), each the first to its field. A constructor another class's runs (`super`)
	 * stores on an object that class may have written, so a class something extends keeps every store, and what reads the
	 * answer is lowered again when a class extends `owner` or stops (`LoweringFacts.layouts`).
	 *
	 * Leaving them out keeps a constructor's code, and the code of every caller it is inlined into, the same when its class
	 * gains a field that starts at zero.
	 */
	function zeroStores(body:TypedBody, owner:String, physicalOwner:Null<String>):Null<Map<Int, Bool>> {
		var found:Null<Array<Int>> = null, stored:Map<String, Bool> = [];
		for (index in 0...body.rootCount) {
			var statement:compiler.types.TypedBody.TypedStmtId = body.poolAt(body.rootStart + index);
			if (body.stmtKindAt(statement) != SFieldAssign)
				break;
			var object:compiler.types.TypedBody.TypedExprId = body.stmtArg0At(statement),
				value:compiler.types.TypedBody.TypedExprId = body.stmtArg2At(statement);
			if (body.exprKindAt(object) != KLocal || body.locals[body.exprArg0At(object)] != TypedLocal.RECEIVER)
				break;
			var type = body.types[body.exprTypeAt(value)], zero = false, literal = true;
			switch body.exprKindAt(value) {
				case KIntLiteral:
					zero = type == TInt && body.exprArg0At(value) == 0;
				case KFloatLiteral:
					var number = body.floats[body.exprArg0At(value)];
					// -0.0 has other bits than the zeroes of a new object.
					zero = type == TFloat && number == 0 && 1 / number > 0;
				case KBoolLiteral:
					zero = type == TBool && body.exprArg0At(value) == 0;
				case KStringLiteral | KNullLiteral:
				default:
					literal = false;
			}
			// Anything else may run code that reads or writes a field.
			if (!literal)
				break;
			var field = body.strings[body.stmtArg1At(statement)];
			if (zero && !stored.exists(field)) {
				if (found == null)
					found = [];
				found.push(statement);
			}
			stored.set(field, true);
		}
		if (found == null || isExtendedClass(owner) || (physicalOwner != null && isExtendedClass(physicalOwner)))
			return null;
		return [for (statement in found)(statement:Int) => true];
	}

	function isExtendedClass(name:String):Bool {
		if (recordsReads)
			readsNow().readLayout(name);
		return facts.isExtended(name);
	}

	function initializeLocal(local:TypedLocal, value:IrValue, builder:IrBuilder, localTypes:IrLocalTypes):Void {
		localTypes.set(local, value.type);
		if (builder.isTerminated())
			return;
		builder.store(local, value);
		var cellClass = scratch.cells.get(local);
		if (cellClass != null) {
			var cell = builder.newObject(cellClass);
			builder.fieldSet(cell, "value", value);
			localTypes.set(scratch.cellLocal(local), Obj(SymbolTable.intern(cellClass)));
			builder.store(scratch.cellLocal(local), cell);
		}
	}

	static final EMPTY_VALUES:std.collections.ReadonlyArray<IrValue> = [];

	/** The program's native ABI, made the first time a C long asks for it (`IrTypeLowering.cLongBits`). */
	var nativeAbi:Null<compiler.ffi.hxi.HxiAbi> = null;

	/** The cell class of capture `name`, which the function's environment must hold in a cell. */
	function captureCell(name:String):String {
		var cellClass = scratch.cellCaptures.get(name);
		if (cellClass == null)
			throw new InternalError('Captured variable "$name" is written but not held in a cell');
		return cellClass;
	}

	/** Origin reason on the instructions of a value copy, so a later pass can recognize and drop unneeded ones. */
	public static inline final ValueCopyReason = "value-copy";

	/** Distinguishes a mutable element receiver from a value copied out of an array. */
	public static inline final ArrayValuePlaceReason = "array-value-place";

	/** The type of the receiver `fn` takes as its first argument, if it takes one. */
	function implicitReceiverType(fn:TypedFunction):Null<IrType> {
		var owner = fn.owner;
		if (owner == null || fn.isStatic || scratch.valueConstructor != null)
			return null;
		return Obj(SymbolTable.intern(fn.physicalOwner == null ? owner : fn.physicalOwner));
	}

	function requireLocalType(localTypes:IrLocalTypes, name:TypedLocal, message:String):IrType {
		var type = localTypes.get(name);
		if (type == null)
			throw new InternalError(message);
		return type;
	}

	/** The type of `local`. The error names it only when it is missing: these run for every local read. */
	function localType(localTypes:IrLocalTypes, local:TypedLocal, missing:String):IrType {
		var type = localTypes.get(local);
		if (type == null)
			throw new InternalError('$missing "${local.text}"');
		return type;
	}

	/** The type of `this`, the environment a closure reads `captured` from (`use` says how). */
	function environmentType(localTypes:IrLocalTypes, use:String, captured:String):IrType {
		var type = localTypes.get(TypedLocal.RECEIVER);
		if (type == null)
			throw new InternalError('$use "$captured" has no environment');
		return type;
	}

	// Public and shared type-lowering entry points (implemented in `IrTypeLowering`).
	public function typeTest(builder:IrBuilder, input:IrValue, target:CompilerType, kind:TypeTestKind):IrValue
		return IrTypeLowering.typeTest(this, builder, input, target, kind);

	public static function enumRuntimeName(type:CompilerType):String
		return IrTypeLowering.enumRuntimeName(type);

	public function lowerType(type:CompilerType):IrType
		return IrTypeLowering.lowerType(this, type);

	public function lowerResult(result:CompilerType):IrType
		return IrTypeLowering.lowerResult(this, result);

	inline function lowerArrayElement(element:CompilerType):IrType
		return IrTypeLowering.lowerArrayElement(this, element);

	inline function abiBoundaryCast(builder:IrBuilder, value:IrValue, target:IrType):IrValue
		return IrTypeLowering.abiBoundaryCast(this, builder, value, target);

	inline function referenceResultCast(builder:IrBuilder, value:IrValue, target:IrType):IrValue
		return IrTypeLowering.referenceResultCast(this, builder, value, target);

	inline function sameIrType(left:IrType, right:IrType):Bool
		return IrTypeLowering.sameIrType(left, right);

	inline function isErasedGenericOwner(type:CompilerType):Bool
		return IrTypeLowering.isErasedGenericOwner(this, type);

	inline function erasedOwnerOperation(type:CompilerType, operation:String, member:String):String
		return IrTypeLowering.erasedOwnerOperation(type, operation, member);
}

/**
 * The facts of the program lowering read beyond the typed code (`compiler.compilation.LoweringFacts`): the structure shapes whose
 * openness it asked, by name, the types whose owner it asked, by signature, and the classes whose observable layout it asked, by
 * name.
 */
class LoweringReads {
	public var shapes(default, null):Null<Map<String, Bool>> = null;
	public var owners(default, null):Null<Map<String, Bool>> = null;
	public var layouts(default, null):Null<Map<String, Bool>> = null;

	public function new() {}

	public function readShape(name:String):Void {
		var names = shapes;
		if (names == null) {
			names = [];
			shapes = names;
		}
		names.set(name, true);
	}

	public function readLayout(className:String):Void {
		var names = layouts;
		if (names == null) {
			names = [];
			layouts = names;
		}
		names.set(className, true);
	}

	public function readOwner(signature:String):Void {
		var signatures = owners;
		if (signatures == null) {
			signatures = [];
			owners = signatures;
		}
		signatures.set(signature, true);
	}
}

/** The owner a type lowers to (`IrGenerator.ownerAlias`), null for none, with the signature it is asked by. */
private class KnownOwner {
	public final signature:String;
	public final owner:Null<String>;

	public function new(signature:String, owner:Null<String>) {
		this.signature = signature;
		this.owner = owner;
	}
}
