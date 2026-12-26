package compiler.ir.gen;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBuilder;
import compiler.ir.IrObjectTable;
import compiler.ir.IrInstructions;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.ir.passes.objects.IrGenericOwnerErasure;
import compiler.semantic.GenericSpecializationPolicy;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeTools;
import compiler.ir.IrVerifier;
import compiler.ir.pipeline.ProgramFacts;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypeTestKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.ValueCopyLayout;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedSwitchBinding;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedBodySwitchArm;
import compiler.types.TypedBody.TypedBodySwitchArrayElement;
import compiler.types.TypedBody.TypedBodySwitchPredicate;
import compiler.types.TypedBody.TypedExprId;
import compiler.ir.IrSsaVariables.IrLocalTypes;
import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.gen.IrMapLowering.MapWalkLocals;
import compiler.ir.IrBlockId;
import compiler.ir.IrTypeIdentity;
import compiler.ir.Ir.IrValue;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrObject;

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
		new haxe.ds.ObjectMap<TypedLocal, compiler.ir.gen.IrBodyLowering.BodyOptionalFieldPlace>();
	public var hasOptionalPlaces = false;
	public var arrayValuePlaceSerial = 0;

	public var observableAccessSerial = 0;
	public var observableConstructorInitialization:Bool;
	public var strictNullSafety:Bool = false;
	public var valueConstructor:Null<String>;

	/** The function's locals kept in a cell, and its captures that are cells, with the cell's class (`TypedFunction`). */
	public var cells:compiler.core.ReadOnlyMap<TypedLocal, String> = EMPTY_CELLS;

	public var cellCaptures:compiler.core.ReadOnlyMap<String, String> = EMPTY_STRINGS;

	/** The locals derived from another local (its cell, a tuple subject's elements), one object per local and spelling. */
	final derivedLocals = new haxe.ds.ObjectMap<TypedLocal, Map<String, TypedLocal>>();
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
		arrayValuePlaceSerial = 0;
		observableAccessSerial = 0;
		observableConstructorInitialization = isConstructor;
		strictNullSafety = false;
		valueConstructor = null;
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
		cells = EMPTY_CELLS;
		cellCaptures = EMPTY_STRINGS;
		if (hasOptionalPlaces) {
			bodyLocalOptionalPlaces.clear();
			hasOptionalPlaces = false;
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
	final mapValueClass:CompilerType->Bool;

	/** The working storage of building a function with locals (`IrBuilder`), reused from one function to the next. */
	var builderScratch = new IrBuilderScratch();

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
		clone.inlineValueObjects = inlineValueObjects;
		clone.inlineValueTable = inlineValueTable;
		clone.flatValueObjects = flatValueObjects;
		clone.recordsReads = recordsReads;
		return clone;
	}

	/** Releases ephemeral lowering scratch once all functions have been generated; `facts` stay intact. */
	public function releaseScratch():Void {
		builderScratch = new IrBuilderScratch();
		scratch = new FunctionScratch(false);
		ownerAliases = new compiler.semantic.SemanticTypeMap<KnownOwner>();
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

	function usesDeclaredEquality(type:CompilerType):Bool
		return switch type {
			case TNullable(element): usesDeclaredEquality(element);
			case TInstance(_, name, _): facts.equatableTypeIds.exists(name.symbol);
			default: false;
		};

	function isValueClassType(type:CompilerType):Bool
		return switch type {
			case TNullable(element): isValueClassType(element);
			case TInstance(_, name, _): facts.valueClassIds.exists(name.symbol);
			default: false;
		};

	/** Whether `source` is an object type extending the object type `target`, so the conversion cannot fail. */
	function isUpcast(source:IrType, target:IrType):Bool {
		var targetId = switch target {
			case Obj(nameSym): var name = nameSym.name();
				compiler.core.Symbol.SymbolTable.known(name);
			default: return false;
		};
		if (targetId.isNone())
			return false;
		var current = switch source {
			case Obj(nameSym): var name = nameSym.name();
				facts.classBaseId(compiler.core.Symbol.SymbolTable.known(name));
			default: return false;
		};
		while (!current.isNone()) {
			if (current == targetId)
				return true;
			current = facts.classBaseId(current);
		}
		return false;
	}

	static function lastSeparator(value:String):Int {
		var index = value.length - 1;
		while (index >= 0 && value.charCodeAt(index) != 46)
			index--;
		return index;
	}

	public function generateFunction(fn:TypedFunction):IrFunction {
		try {
			var retention:compiler.ir.IrFunction.IrRetention = fn.isExposed == true ? Expose : fn.isKept == true
				? Keep : Reachable;
			var kind:compiler.ir.IrFunction.IrFunctionKind = switch fn.role {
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
			return generateBody(fn, kind, retention);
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
		} catch (error:haxe.Exception) {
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
		var builder = new IrBuilder(builderScratch, inlineValueTable, true), localTypes = builder.localTypes();
		loopContexts.truncate(0);
		// Arguments are defined at entry, before anything the body emits.
		var receiverType = implicitReceiverType(fn),
			hasCells = !compiler.core.Maps.isEmpty(fn.cells),
			passed:Null<Array<TypedLocal>> = hasCells ? [] : null,
			nonNullMask = 0,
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
				if (strictFn && fn.isExposed != true && argument.filledByCallee != true && argIndex < 30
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
		if (body != null)
			IrBodyLowering.lowerRoot(this, body, builder, localTypes, fn.span.end);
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
		return builder.finish(fn.name, resultType, kind, null, fn.isInline == true, retention, nonNullMask);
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

	static final EMPTY_VALUES:haxe.ds.ReadOnlyArray<IrValue> = [];

	/**
	 * Values whose HashLink representation does not begin with an `hl_type *`
	 * must be boxed before crossing a native `_DYN` parameter. GC-managed
	 * references already have the dynamic header and must retain their identity.
	 */
	function requiresDynamicBox(type:IrType):Bool
		return switch type {
			case Abstract(_), Bytes, ManagedBytes, TypeRef, Iterator(_): true;
			default: false;
		};

	function referenceCastType(type:IrType):Bool
		return switch type {
			case Obj(_), Virtual(_), Structure(_), Function(_, _), Array(_), Abstract(_), ManagedBytes: true;
			default: false;
		};

	/**
	 * A cast of a Dynamic to `target`. A cast to an array type checks the elements on a target whose arrays record their element
	 * type (`IrTargetLowering`), not here.
	 */
	inline function checkedCast(builder:IrBuilder, value:IrValue, target:IrType):IrValue
		return builder.safeCast(value, target);

	/**
	 * A `Null` of the sized integer type `width` as a Dynamic: null, or a box of its width, as the sized value boxes (ADR
	 * 0024 decision 5). Its own box is its compute type's.
	 */
	function boxNullableSized(value:IrValue, width:IrType, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var result = builder.internalLocal('sized-box');
		localTypes.set(result, Dyn);
		builder.store(result, builder.constNull(Dyn));
		var present = builder.createBlock(), after = builder.createBlock();
		builder.branch(builder.equal(value, builder.constNull(value.type)), after, present);
		builder.select(present);
		builder.store(result, IrInstructions.toDynSized(builder, abiBoundaryCast(builder, value,
			IrTypeTools.valueType(width)), width));
		builder.jump(after);
		builder.select(after);
		return builder.load(result, Dyn);
	}

	function abiBoundaryCast(builder:IrBuilder, value:IrValue, target:IrType):IrValue {
		if (sameIrType(value.type, target))
			return value;
		// A shared reference is a reference held as a Dynamic: any reference, or a Dynamic holding one, becomes one unchecked.
		if (target.match(Dyn | SharedRef))
			return builder.toDyn(value, target);
		var nullableTarget = IrTypeTools.nullableElement(target);
		if (nullableTarget != null) {
			// A primitive boxes straight into its nullable type; any other dynamic value is cast, which converts a box of
			// another kind, so that a Null<Int> holds an Int box or null.
			if (sameIrType(value.type, nullableTarget))
				return builder.toDyn(value, target);
			return builder.safeCast(IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value), target);
		}
		if (IrTypeTools.isDynamic(value.type))
			return checkedCast(builder, value, target);
		if (referenceCastType(value.type) && referenceCastType(target))
			return checkedCast(builder, builder.toDyn(value), target);
		throw new InternalError('Unsupported ABI boundary cast from ${value.type} to $target');
	}

	function referenceResultCast(builder:IrBuilder, value:IrValue, target:IrType):IrValue {
		if (sameIrType(value.type, target))
			return value;
		return abiBoundaryCast(builder, IrTypeTools.isDynamic(value.type) ? value : builder.toDyn(value), target);
	}

	function sameIrType(left:IrType, right:IrType):Bool
		return switch left {
			case Obj(nameSym): var name = nameSym.name();
				switch right {
					case Obj(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Enum(nameSym): var name = nameSym.name();
				switch right {
					case Enum(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Abstract(nameSym): var name = nameSym.name();
				switch right {
					case Abstract(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Virtual(nameSym): var name = nameSym.name();
				switch right {
					case Virtual(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Structure(nameSym): var name = nameSym.name();
				switch right {
					case Structure(otherSym): var other = otherSym.name();
						name == other;
					default: false;
				};
			case Nullable(element): switch right {
					case Nullable(other): sameIrType(element, other);
					default: false;
				};
			case Array(element): switch right {
					case Array(other): sameIrType(element, other);
					default: false;
				};
			case Iterator(element): switch right {
					case Iterator(other): sameIrType(element, other);
					default: false;
				};
			case Function(arguments, result): switch right {
					case Function(otherArguments, otherResult):
						if (arguments.length != otherArguments.length || !sameIrType(result, otherResult)) false;
						else {
							var same = true;
							for (index in 0...arguments.length)
								if (!sameIrType(arguments[index], otherArguments[index]))
									same = false;
							same;
						}
					default: false;
				};
			default: IrTypeIdentity.same(left, right);
		};

	/** The cell class of capture `name`, which the function's environment must hold in a cell. */
	function captureCell(name:String):String {
		var cellClass = scratch.cellCaptures.get(name);
		if (cellClass == null)
			throw new InternalError('Captured variable "$name" is written but not held in a cell');
		return cellClass;
	}

	/** A new instance with the same field values; nested value classes that need copying are copied in turn. */
	/** Origin reason on the instructions of a value copy, so a later pass can recognize and drop unneeded ones. */
	public static inline var ValueCopyReason = "value-copy";

	/** Distinguishes a mutable element receiver from a value copied out of an array. */
	public static inline var ArrayValuePlaceReason = "array-value-place";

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

	/**
	 * `lowered`, the value of an expression of type `type`, as a Dynamic. A sized value boxes from its width, not its
	 * register's type (ADR 0024 step 6).
	 */
	function boxTyped(type:CompilerType, lowered:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue {
		var nullable = nullableWidth(type);
		return nullable != null ? boxNullableSized(lowered, nullable, builder,
			localTypes) : IrInstructions.toDynSized(builder, lowered, lowerArrayElement(type));
	}

	/** Whether a value of `type` boxes differently from its register's type: a sized integer, or a `Null` of one. */
	function boxesByWidth(type:CompilerType):Bool
		return nullableWidth(type) != null || IrTypeTools.isIntegerStorage(lowerArrayElement(type));

	/** The sized integer type a `Null` of `type` holds, or null when `type` is no `Null` of one. */
	function nullableWidth(type:CompilerType):Null<IrType>
		return switch type {
			case TNullable(inner) if (IrTypeTools.isIntegerStorage(lowerArrayElement(inner))): lowerArrayElement(inner);
			default: null;
		};

	function isUnsigned32(type:CompilerType):Bool
		return switch type {
			case TAbstract(_, _, representation): isUnsigned32(representation);
			case TNativeScalar("u32" | "c_uint"): true;
			default: false;
		};

	/** Use a typed dispatch ABI only when the instantiated interface signature differs from its erased contract. */
	function typedInterfaceForCall(type:CompilerType, method:String, result:IrType,
			arguments:Array<IrType>):Null<String> {
		var name:Null<String> = switch type {
			case TInstance(NominalKind.Interface, interfaceName, _): interfaceName.name;
			case TNullable(inner),
				TAbstract(_, _, inner): return typedInterfaceForCall(inner, method, result, arguments);
			default: null;
		};
		if (name == null)
			return null;
		function find(current:String, visited:Map<String, Bool>):Null<compiler.types.TypedAst.TypedInterfaceMethod> {
			if (visited.exists(current))
				return null;
			visited.set(current, true);
			var declaration = facts.typedInterfaceContract(current);
			if (declaration == null)
				return null;
			for (candidate in declaration.methods)
				if (candidate.name == method)
					return candidate;
			for (base in declaration.bases) {
				var candidate = find(base, visited);
				if (candidate != null)
					return candidate;
			}
			return null;
		}
		var contract = find(name, []);
		if (contract == null || contract.arguments.length != arguments.length)
			return null;
		if (!IrVerifier.sameType(lowerResult(contract.result), result))
			return name;
		for (index in 0...arguments.length)
			if (!IrVerifier.sameType(lowerType(contract.arguments[index]), arguments[index]))
				return name;
		return null;
	}

	/** Whether a method of a value of `type` can run a subclass's or an implementing class's method: a class (not a value type) or an interface. */
	function dispatchesVirtually(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): dispatchesVirtually(inner);
			case TInstance(NominalKind.Class, name, _): !facts.valueClassIds.exists(name.symbol);
			case TInstance(NominalKind.Interface, _, _): true;
			default: false;
		};

	function isIdentityReference(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isIdentityReference(inner);
			case TInstance(NominalKind.Class, name, _): !facts.valueClassIds.exists(name.symbol);
			case TInstance(NominalKind.Interface, _, _): true;
			case TAnonymous(name, _): !facts.isValueClass(name);
			default: false;
		};

	/**
	 * Whether `input`, a `Dynamic`, is of the runtime type `target` as `kind` tests: what `TTypeTest` lowers to, and each arm of
	 * the test against a type held as a value (`IrTypeDescriptors.isInstance`), so the two agree.
	 */
	public function typeTest(builder:compiler.ir.IrBuilder, input:IrValue, target:CompilerType,
			kind:TypeTestKind):IrValue {
		var intrinsic = switch kind {
			case Instance: "__std_is_of_type";
			case Exact: "__std_is_exact_type";
		};
		var origin = switch target {
			case TInstance(NominalKind.Class, name, _) if (facts.genericClassIds.exists(name.symbol)): name.name;
			default: null;
		};
		if (origin != null)
			return builder.call(IrGenericOwnerErasure.typeTestName(origin, kind == Exact), [input], Bool);
		var tested = switch target {
			case TInstance(NominalKind.Enum, name, _): Enum(SymbolTable.intern(name.name));
			// A number type of a width tests as that width's runtime type, which its boxes have (ADR 0024 decision 5).
			default: lowerArrayElement(target);
		};
		return builder.call(intrinsic, [input, builder.typeValue(tested)], Bool);
	}

	/** The runtime name of enum type `type`, which its IR type and values carry (`EnumRuntimeType.name`). */
	public static function enumRuntimeName(type:CompilerType):String {
		var name = compiler.types.typing.enums.EnumRuntimeType.name(type);
		if (name == null)
			throw new InternalError("Expected an enum type");
		return name;
	}

	public function lowerType(type:CompilerType):IrType
		return switch type {
			// The typer replaces every type variable before a body leaves it (Monomorphs).
			case TMonomorph(cell): throw new InternalError('Internal error: the type of ${cell.origin} reached IR generation unresolved');
			case TAbstract(declaration, _, _) if (isRawPointer(declaration)): RawPtr;
			case TAbstract(declaration, _,
				_) if (GenericSpecializationPolicy.isSharedReferenceDeclaration(declaration)):
				SharedRef;
			case TAbstract(_, _, representation): lowerType(representation);
			case TInt: I32;
			case TInt64: I64;
			case TBool: Bool;
			case TFloat | TQuantity(_): F64;
			case TNativeScalar("f32"): F32;
			case TNativeScalar("i64" | "u64" | "c_long" | "c_ulong" | "c_long_long" | "c_ulong_long" | "c_size"): I64;
			case TNativeScalar("c_bool"): Bool;
			case TNativeScalar(_): I32;
			case TString: Bytes;
			case TBytes: ManagedBytes;
			case THlBytes: RawPtr;
			case TDynamic: Dyn;
			case TNativeAbstract(name): Abstract(SymbolTable.intern(name));
			// It makes no value. Where one is expected the expression takes that type instead (`ConversionResolver`); a statement's
			// stays Never, which control flow reads to know that nothing runs after it.
			case TNever: Void;
			case TRange: Array(I32);
			case TVoid: Void;
			case TTypeParameter(owner,
				name): throw new InternalError('Unsubstituted type parameter "$owner.$name" reached IR lowering');
			case TInstance(kind, name, arguments):
				switch kind {
					case NominalKind.Class:
						// An owner alias is made only for a generic class with type arguments, so a class without any needs no signature string.
						var physical = arguments.length == 0
							? null : ownerAlias(type);
						physical == null
							&& isErasedGenericOwner(type)
							? Dyn : Obj(SymbolTable.intern(physical == null ? name.name : physical));
					// `EnumValue` is an enum value boxed as for `Dynamic` (`TypeRelations.isEnumValueType`).
					case NominalKind.Interface: name == DeclarationId.ENUM_VALUE
						? Dyn : Virtual(SymbolTable.intern(name.name));
					case NominalKind.Enum: Enum(SymbolTable.intern(enumRuntimeName(type)));
					case NominalKind.NativeValue: throw new InternalError('Native value record "$name" cannot be lowered as a managed value');
					default: throw new InternalError('Unknown nominal kind $kind');
				}
			case TMap(key, value): Obj(SymbolTable.intern(IrMapLowering.specializedMapOwner(this, key, value)));
			case TKeyPath(root, value,
				_): Obj(SymbolTable.intern(compiler.types.KeyPathType.descriptorName(root, value)));
			case TNull: Void;
			// Preserve the payload type in IR so stored optionals can acquire a flag and inline layout. The
			// existing backends still use the boxed dynamic representation until that lowering is implemented.
			case TNullable(element):
				var representation = TypeRelations.abstractRepresentation(element);
				switch representation {
					case TInstance(NominalKind.Class, name,
						_) if (facts.valueClassIds.exists(name.symbol)): Nullable(Obj(SymbolTable.intern(name.name)));
					default: TypeRelations.isReference(element)
						? lowerType(element) : nullablePrimitive(lowerType(element));
				}
			case TArray(element): Array(lowerArrayElement(element));
			case TIterator(element): Iterator(lowerArrayElement(element));
			case TFunction(arguments, result, _): Function([
				for (argument in arguments)
					if (!argument.match(TVoid)) lowerType(argument)
			],
				lowerResult(result));
			// A value-type record or a closed structure (ADR 0040) is its record object type; an open or live structure is Structure(name).
			case TAnonymous(name, _): facts.isValueClass(name)
				|| !isOpenStructure(name) ? Obj(SymbolTable.intern(name)) : Structure(SymbolTable.intern(name));
		};

	/**
	 * The IR type a function's result is declared with: a sized integer keeps its width, as an array element does, so a box
	 * made from the result (a dynamic call, a closure called through `Dynamic`) holds the value (ADR 0024 step 6); a call's
	 * value is held in the compute type (`IrTypeTools.valueType`).
	 */
	public function lowerResult(result:CompilerType):IrType
		return lowerArrayElement(result);

	/** The IR type an array keeps `element` as: a sized integer keeps its width and signedness (ADR 0024 decision 7). */
	function lowerArrayElement(element:CompilerType):IrType
		return switch TypeRelations.abstractRepresentation(element) {
			case TNativeScalar("i8"): I8;
			case TNativeScalar("u8"): U8;
			case TNativeScalar("i16"): I16;
			case TNativeScalar("u16"): U16;
			case TNativeScalar("u32"): U32;
			case TNativeScalar("u64"): U64;
			default: lowerType(element);
		};

	/** An erased generic owner can reference any of its concrete specialized layouts. */
	/** Whether `type` reaches its members through the erased owner: a generic class at `Dynamic`; never a generic struct, whose one layout serves every instantiation. */
	function isErasedGenericOwner(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, arguments) if (facts.genericClassIds.exists(name.symbol)
				&& !facts.valueClassIds.exists(name.symbol)):
				var erased = false;
				for (argument in arguments)
					if ((switch (argument) {
						case TDynamic: true;
						default: false;
					}))
						erased = true;
				erased;
			default: false;
		};

	function erasedOwnerOperation(type:CompilerType, operation:String, member:String):String
		return switch type {
			case TInstance(NominalKind.Class, name, _): compiler.semantic.GeneratedNames.erasedOperation(name.name,
				operation, member);
			default: throw new InternalError("Erased generic operation requires a class owner");
		};

	function directBaseMethod(name:String, localTypes:IrLocalTypes):Bool {
		var current = switch localTypes.get(TypedLocal.RECEIVER) {
			case Obj(valueSym): var value = valueSym.name();
				compiler.core.Symbol.SymbolTable.known(value);
			default: compiler.core.Symbol.SymbolId.NONE;
		};
		while (!current.isNone()) {
			current = facts.classBaseId(current);
			if (!current.isNone() && StringTools.startsWith(name, current.name() + "."))
				return true;
		}
		return false;
	}

	/** `Nullable` of a boxed primitive, `Dyn` for anything else a nullable can hold. */
	function nullablePrimitive(element:IrType):IrType
		return switch element {
			case I32, I64, F64, F32, Bool: Nullable(element);
			default: Dyn;
		};

	function isRawPointer(declaration:compiler.types.DeclarationIndex.DeclarationId):Bool
		return StringTools.endsWith(declaration.name, "RawPtr");

	function unreachableValue(type:IrType, builder:IrBuilder):IrValue
		return switch type {
			case I32: builder.constInt(0);
			case Bool: builder.constBool(false);
			case F64: builder.constFloat(0.0);
			case Void: builder.constVoid();
			default: builder.constNull(type);
		};

	/** `value` after an increment (`delta` > 0) or a decrement by `one`, wrapped at the width of a narrow `type`. */
	function stepped(type:CompilerType, value:IrValue, one:IrValue, delta:Int, builder:IrBuilder):IrValue
		return wrapNarrow(delta > 0 ? builder.add(value, one) : builder.sub(value, one), type, builder);

	/**
	 * `value`, an Int that a narrow integer type's operation computed, wrapped at its width: sign-extended for Int8 and
	 * Int16, masked for UInt8 and UInt16 (ADR 0024). Any other type's value is returned as it is.
	 */
	function wrapNarrow(value:IrValue, type:CompilerType, builder:IrBuilder):IrValue
		return switch type {
			case TNativeScalar("i8"): builder.shiftRight(builder.shiftLeft(value, builder.constInt(24)),
				builder.constInt(24));
			case TNativeScalar("i16"): builder.shiftRight(builder.shiftLeft(value, builder.constInt(16)),
				builder.constInt(16));
			case TNativeScalar("u8"): builder.bitAnd(value, builder.constInt(0xff));
			case TNativeScalar("u16"): builder.bitAnd(value, builder.constInt(0xffff));
			case TNativeScalar(name) if (cLongBits(name) == 32):
				var shifted = builder.shiftLeft(value, builder.constInt(32));
				name == "c_long" ? builder.shiftRight(shifted,
					builder.constInt(32)) : builder.unsignedShiftRight(shifted,
					builder.constInt(32));
			default: value;
		};

	/**
	 * The bits of a C type held in an I64 (`c_long`, `c_ulong`, `c_size`) on the program's native ABI, 0 for any other type.
	 * Where they are 32, a value of the type is wrapped to them, as a narrow integer's is to its width: a C record would store
	 * no more, and the value is the same in a local, a field and a C call.
	 */
	function cLongBits(name:String):Int {
		if ((name != "c_long" && name != "c_ulong" && name != "c_size") || facts.nativeAbiTarget == "")
			return 0;
		var abi = nativeAbi;
		if (abi == null)
			nativeAbi = abi = compiler.ffi.hxi.HxiAbi.forTarget(facts.nativeAbiTarget);
		return name == "c_size" ? abi.pointerBits : abi.longBits;
	}

	/** The program's native ABI, made the first time a C long asks for it. */
	var nativeAbi:Null<compiler.ffi.hxi.HxiAbi> = null;

	function incrementOne(type:CompilerType, builder:IrBuilder):IrValue
		return switch type {
			case TInt, TNativeScalar("i8" | "u8" | "i16" | "u16" | "u32"): builder.constInt(1);
			case TInt64, TNativeScalar("u64"): builder.constInt(1, I64);
			case TNativeScalar("f32"): builder.constFloat(1.0, F32);
			default: builder.constFloat(1.0);
		};

	// Inline delegates for sibling lowering modules (`IrBodyLowering`).
	inline function lowerMapGet(builder:IrBuilder, map:IrValue, key:IrValue, keyType:CompilerType,
			valueType:CompilerType, ?resultType:CompilerType):IrValue
		return IrMapLowering.lowerMapGet(this, builder, map, key, keyType, valueType, resultType);

	inline function lowerMapSet(builder:IrBuilder, map:IrValue, key:IrValue, value:IrValue, keyType:CompilerType,
			valueType:CompilerType):IrValue
		return IrMapLowering.lowerMapSet(this, builder, map, key, value, keyType, valueType);

	inline function lowerMapAllocation(builder:IrBuilder, key:CompilerType, value:CompilerType)
		return IrMapLowering.lowerMapAllocation(this, builder, key, value);

	inline function lowerSpecializedMapCall(builder:IrBuilder, map:IrValue, operation:String,
			arguments:Array<IrValue>,
			key:CompilerType, value:CompilerType,
			result:IrType):IrValue
		return IrMapLowering.lowerSpecializedMapCall(this, builder, map, operation, arguments, key, value, result);

	inline function lowerMapKey(builder:IrBuilder, key:IrValue, keyType:CompilerType)
		return IrMapLowering.lowerMapKey(this, builder, key, keyType);

	inline function lowerMapWalkCallByTypes(builder:IrBuilder, key:CompilerType, value:CompilerType,
			operation:String,
			arguments:Array<IrValue>, result:IrType):IrValue
		return IrMapLowering.lowerMapWalkCallByTypes(this, builder, key, value, operation, arguments, result);

	inline function startMapWalkValue(keyType:CompilerType, valueType:CompilerType, mapType:IrType, mapValue:IrValue,
			names:MapWalkLocals, builder:IrBuilder, localTypes:IrLocalTypes):Void
		IrMapLowering.startMapWalkValue(this, keyType, valueType, mapType, mapValue, names, builder, localTypes);

	inline function stepMapWalkByTypes(keyType:CompilerType, valueType:CompilerType, mapType:IrType,
			names:MapWalkLocals,
			body:IrBlockId, after:IrBlockId, builder:IrBuilder):Void
		IrMapLowering.stepMapWalkByTypes(this, keyType, valueType, mapType, names, body, after, builder);

	inline function bindMapWalkEntryByTypes(keyType:CompilerType, valueType:CompilerType, mapType:IrType,
			names:MapWalkLocals,
			keyLocal:Null<TypedLocal>, valueLocal:Null<TypedLocal>, builder:IrBuilder,
			localTypes:IrLocalTypes):Void
		IrMapLowering.bindMapWalkEntryByTypes(this, keyType, valueType, mapType, names, keyLocal, valueLocal, builder,
			localTypes);

	inline function mapWalkNames(builder:IrBuilder)
		return IrMapLowering.mapWalkNames(this, builder);

	inline function lowerMapKeys(builder:IrBuilder, localTypes:IrLocalTypes, map:IrValue, keyType:CompilerType,
			valueType:CompilerType):IrValue
		return IrMapLowering.lowerMapKeys(this, builder, localTypes, map, keyType, valueType);

	inline function flatValueObjectName(type:CompilerType)
		return IrValueAndArrayLowering.flatValueObjectName(this, type);

	inline function flatObjectName(type:IrType)
		return IrValueAndArrayLowering.flatObjectName(this, type);

	inline function valueRepresentationName(type:CompilerType)
		return IrValueAndArrayLowering.valueRepresentationName(this, type);

	inline function isNullableValueType(type:CompilerType)
		return IrValueAndArrayLowering.isNullableValueType(this, type);

	inline function isValueType(type:CompilerType)
		return IrValueAndArrayLowering.isValueType(this, type);

	inline function optionalStoredFieldOwner(type:IrType, field:String):Null<String>
		return IrValueAndArrayLowering.optionalStoredFieldOwner(this, type, field);

	inline function isInlineAtomic(type:IrType)
		return IrValueAndArrayLowering.isInlineAtomic(this, type);

	inline function optionalFieldOwner(type:IrType, field:String):String
		return IrValueAndArrayLowering.optionalFieldOwner(this, type, field);

	inline function prepareOptionalFieldPlaceFromOwner(owner:IrValue, field:String, pathParts:Array<String>,
			checkedDepth:Int, builder:IrBuilder, localTypes:IrLocalTypes)
		return IrValueAndArrayLowering.prepareOptionalFieldPlaceFromOwner(this, owner, field, pathParts, checkedDepth,
			builder, localTypes);

	inline function flatFieldAtPath(recordName:String, path:Array<String>)
		return IrValueAndArrayLowering.flatFieldAtPath(this, recordName, path);

	inline function flatFieldPointer(pointer:IrValue, offset:Int, builder:IrBuilder)
		return IrValueAndArrayLowering.flatFieldPointer(this, pointer, offset, builder);

	inline function lowerFlatValueLoad(name:String, pointer:IrValue, builder:IrBuilder,
			visiting:Array<String>):IrValue
		return IrValueAndArrayLowering.lowerFlatValueLoad(this, name, pointer, builder, visiting);

	inline function lowerFlatValueStore(name:String, pointer:IrValue, value:IrValue, builder:IrBuilder,
			visiting:Array<String>):Void
		IrValueAndArrayLowering.lowerFlatValueStore(this, name, pointer, value, builder, visiting);

	inline function copyValue(builder:IrBuilder, source:IrValue, layout:ValueCopyLayout,
			localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.copyValue(this, builder, source, layout, localTypes);

	inline function lowerArraySortValues(element:CompilerType, comparatorType:IrType, spanStart:Int, arrayValue:IrValue,
			comparatorValue:IrValue, builder:IrBuilder, localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerArraySortValues(this, element, comparatorType, spanStart, arrayValue,
			comparatorValue, builder, localTypes);

	inline function lowerSwitchArrayPattern(body:TypedBody, elements:Array<TypedBodySwitchArrayElement>,
			subjectLocal:TypedLocal, subjectType:IrType, tuple:Bool, caseIndex:Int, checkBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrBuilder, localTypes:IrLocalTypes):Void
		IrSwitchLowering.lowerSwitchArrayPattern(this, body, elements, subjectLocal, subjectType, tuple, caseIndex,
			checkBlock, matchBlock, nextBlock, builder, localTypes);

	inline function throwUnmatchedNull(builder:IrBuilder)
		return IrSwitchLowering.throwUnmatchedNull(this, builder);

	inline function tupleElementLocal(subject:TypedLocal, index:Int)
		return IrSwitchLowering.tupleElementLocal(this, subject, index);

	inline function lowerSwitchArrayPatternBindings(body:TypedBody, elements:Array<TypedBodySwitchArrayElement>,
			subjectLocal:TypedLocal, subjectType:IrType, tuple:Bool, spanFile:compiler.core.Source.SourceFile,
			spanStart:Int, spanEnd:Int, builder:IrBuilder, localTypes:IrLocalTypes):Void
		IrSwitchLowering.lowerSwitchArrayPatternBindings(this, body, elements, subjectLocal, subjectType, tuple,
			spanFile, spanStart, spanEnd, builder, localTypes);

	inline function lowerEnumPredicates(body:TypedBody, subjectLocal:TypedLocal, subjectType:IrType,
			constructorIndex:Int, predicates:haxe.ds.ReadOnlyArray<TypedBodySwitchPredicate>, firstBlock:IrBlockId,
			matchBlock:IrBlockId, nextBlock:IrBlockId, builder:IrBuilder, localTypes:IrLocalTypes):Void
		IrSwitchLowering.lowerEnumPredicates(this, body, subjectLocal, subjectType, constructorIndex, predicates,
			firstBlock, matchBlock, nextBlock, builder, localTypes);

	inline function lowerEnumBinding(builder:IrBuilder, subject:IrValue, constructorIndex:Int,
			binding:TypedSwitchBinding):IrValue
		return IrSwitchLowering.lowerEnumBinding(this, builder, subject, constructorIndex, binding);

	inline function enumPayload(builder:IrBuilder, subject:IrValue, constructor:Int, field:Int,
			type:IrType):IrValue
		return IrSwitchLowering.enumPayload(this, builder, subject, constructor, field, type);

	inline function isNullableEnumType(type:CompilerType)
		return IrSwitchLowering.isNullableEnumType(this, type);

	inline function nullableSwitchValueType(type:CompilerType)
		return IrSwitchLowering.nullableSwitchValueType(this, type);

	inline function readsNullAsFalse(body:TypedBody, subject:CompilerType, arms:Array<TypedBodySwitchArm>,
			hasDefault:Bool):Bool
		return IrSwitchLowering.readsNullAsFalse(this, body, subject, arms, hasDefault);

	inline function nullReachesFallback(subject:CompilerType, nullAsFalse:Bool)
		return IrSwitchLowering.nullReachesFallback(this, subject, nullAsFalse);

	inline function isEnumType(type:CompilerType)
		return IrSwitchLowering.isEnumType(this, type);

	inline function isDirectEnumType(type:CompilerType)
		return IrSwitchLowering.isDirectEnumType(this, type);

	inline function lowerNullableEnumEqualityFlags(leftNull:Bool, rightNull:Bool, left:IrValue, right:IrValue,
			builder:IrBuilder, localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerNullableEnumEqualityFlags(this, leftNull, rightNull, left, right, builder,
			localTypes);

	inline function lowerObservableFieldReadValue(receiverValue:IrValue, ownerType:CompilerType, field:String,
			fieldBit:Int, resultType:IrType, builder:IrBuilder, localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerObservableFieldReadValue(this, receiverValue, ownerType, field, fieldBit,
			resultType, builder, localTypes);

	inline function observableFieldChanged(type:CompilerType, before:IrValue, after:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.observableFieldChanged(this, type, before, after, builder, localTypes);

	inline function lowerObservableFieldWrite(receiver:IrValue, ownerType:CompilerType, field:String, fieldBit:Int,
			fieldType:CompilerType, before:IrValue, after:IrValue, builder:IrBuilder, localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerObservableFieldWrite(this, receiver, ownerType, field, fieldBit, fieldType,
			before, after, builder, localTypes);

	/** Reads `field` of `owner`, through the erased generic owner's operation when `owner` is a `Dyn` of one. */
	inline function observableOwnerGet(builder:IrBuilder, owner:IrValue, ownerType:CompilerType, field:String,
			type:IrType):IrValue
		return IrValueAndArrayLowering.observableOwnerGet(this, builder, owner,
			IrValueAndArrayLowering.erasedObservableOwner(this, owner, ownerType), field, type);

	inline function arrayValueElement(type:IrType)
		return IrValueAndArrayLowering.arrayValueElement(this, type);

	inline function lowerEmptyReadOnlyArray(builder:IrBuilder, element:CompilerType):IrValue
		return IrValueAndArrayLowering.lowerEmptyReadOnlyArray(this, builder, element);

	inline function lowerArrayAllocation(builder:IrBuilder, element:CompilerType, length:IrValue):IrValue
		return IrValueAndArrayLowering.lowerArrayAllocation(this, builder, element, length);

	inline function arrayElementType(array:IrValue)
		return IrValueAndArrayLowering.arrayElementType(this, array);

	inline function elementGet(builder:IrBuilder, array:IrValue, index:IrValue, type:IrType,
			?elementType:CompilerType):IrValue
		return IrValueAndArrayLowering.elementGet(this, builder, array, index, type, elementType);

	inline function elementSet(builder:IrBuilder, array:IrValue, index:IrValue, value:IrValue):Void
		IrValueAndArrayLowering.elementSet(this, builder, array, index, value);

	inline function lowerDynamicChangeEquality(left:IrValue, right:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerDynamicChangeEquality(this, left, right, builder, localTypes);

	inline function lowerFloatMapKeyEquality(left:IrValue, right:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerFloatMapKeyEquality(this, left, right, builder, localTypes);

	inline function lowerNullableScalarEquality(left:IrValue, right:IrValue, builder:IrBuilder,
			localTypes:IrLocalTypes):IrValue
		return IrValueAndArrayLowering.lowerNullableScalarEquality(this, left, right, builder, localTypes);

	inline function usesArraySearchEquality(element:CompilerType):Bool
		return IrValueAndArrayLowering.usesArraySearchEquality(this, element);

	inline function lowerValueArrayIndexOf(builder:IrBuilder, localTypes:IrLocalTypes, element:CompilerType,
			arguments:Array<IrValue>):IrValue
		return IrValueAndArrayLowering.lowerValueArrayIndexOf(this, builder, localTypes, element, arguments);

	inline function lowerValueArrayRemove(builder:IrBuilder, localTypes:IrLocalTypes, element:CompilerType,
			arguments:Array<IrValue>):IrValue
		return IrValueAndArrayLowering.lowerValueArrayRemove(this, builder, localTypes, element, arguments);

	inline function lowerArrayNativeCall(builder:IrBuilder, element:CompilerType, operation:String,
			arguments:Array<IrValue>,
			resultType:IrType):IrValue
		return IrValueAndArrayLowering.lowerArrayNativeCall(this, builder, element, operation, arguments, resultType);

	static inline final MIN_INT_TABLE_CASES = IrSwitchLowering.MIN_INT_TABLE_CASES;
	static inline final INT_TABLE_SPREAD = IrSwitchLowering.INT_TABLE_SPREAD;
	static inline final MAX_INT_TABLE_SIZE = IrSwitchLowering.MAX_INT_TABLE_SIZE;

	static inline function isNullableScalar(type:IrType):Bool
		return IrValueAndArrayLowering.isNullableScalar(type);

	static inline function isBoolType(type:CompilerType):Bool
		return IrSwitchLowering.isBoolType(type);

	static inline function boolLiteral(body:TypedBody, id:TypedExprId):Null<Bool>
		return IrSwitchLowering.boolLiteral(body, id);
}

/** A switch on an enum or dense `Int` as a jump table (`IrBodyLowering.bodySwitchTablePlan`). Arms are by index; -1 is none (the default). */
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

typedef SwitchTablePlan = {
	/** Per arm, the arm to run when its argument patterns or guard fail. */
	final fallbacks:Array<Int>;

	/** Per constructor index, the first arm naming it. */
	final entries:Array<Int>;

	/** The arm a null subject goes to: the first `case null`, else the catch-all. */
	final nullArm:Int;

	final catchAll:Int;
	final nullable:Bool;

	/** Null for a switch on an enum's constructor index; for an `Int` switch, the smallest case, which is entry 0. */
	final offset:Null<Int>;
}
