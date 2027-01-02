package compiler.ir;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolKeyIterator;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.passes.arrays.IrValueArrayElementRewrite;
import compiler.ir.passes.arrays.IrValueArrayElements;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueLaneRuntime;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrEnum;
import compiler.ir.IrFunction.IrFunctionKind;

/** A function's or native's signature as the verifier checks calls against it. */
typedef IrSignature = {arguments:Array<IrType>, result:IrType, kind:IrFunctionKind};

/** Rejects malformed or ill-typed SSA programs before backend lowering. */
@:allow(compiler.ir)
class IrVerifier {
	/** After value-array lowering, no ordinary array operation reads or writes an array of inline value lanes. */
	public static function verifyValueArraysLowered(program:IrProgram):Void {
		var lanes = new IrValueArrayLanes(program);
		for (fn in program.functions)
			lanes.check(fn);
	}

	/**
	 * Generated IR is the same for every target (ADR 0003 layer 4): it calls nothing the target lowering makes in a target's
	 * place (`IrTargetLowering.isTargetName`), no empty array singleton, no value-array storage name, no optional-field slot
	 * or helper, and no optional-value box helper.
	 */
	public static function verifyTargetFree(fn:IrFunction, declarations:IrObjectTable):Void {
		IrVerifierDecls.verifyTargetFree(fn, declarations);
	}

	/** After inline-enum lowering, no function carries an unlowered inline enum value or operation. */
	public static function verifyInlineEnumsLowered(program:IrProgram):Void {
		IrVerifierDecls.verifyInlineEnumsLowered(program);
	}

	/**
	 * Whether `fn` tests a `Dynamic` against the descriptors of the enums it was made for, which an inline enum keeps as its nominal
	 * descriptor: an enum Dynamic type test or equality dispatcher (`IrEnumDynamicDispatch`), as it declares.
	 */
	public static function testsByEnumDescriptor(fn:IrFunction):Bool
		return switch fn.kind {
			case EnumDynamicTest(_, _), EnumDynamicEquality(_): true;
			default: false;
		};

	public static function verify(program:IrProgram):Void {
		verifySelected(program, null);
	}

	/** Verifies `functions` against the declarations of `context` (its natives, objects, interfaces, enums and statics). */
	public static function verifyIn(context:IrProgram, functions:Array<IrFunction>):Void {
		var program = new IrProgram(context.entryPoint);
		program.natives = context.natives;
		program.cNatives = context.cNatives;
		program.objects = context.objects;
		program.interfaces = context.interfaces;
		program.enums = context.enums;
		program.staticFields = context.staticFields;
		program.functions = functions;
		verify(program);
	}

	/** Verify shared program metadata and only the named function bodies. */
	public static function verifyFunctions(program:IrProgram, names:Map<String, Bool>):Void {
		verifySelected(program, names);
	}

	static function verifySelected(program:IrProgram, selected:Null<Map<String, Bool>>):Void {
		var checked = prepare(program, false), inlineEnums = checked.inlineEnums;
		if (inlineEnums != null)
			for (fn in program.functions)
				inlineEnums.check(fn);
		for (fn in program.functions)
			if (selected == null || selected.exists(fn.name))
				checked.verify(fn);
	}

	/**
	 * Checks what the program declares and how its functions fit together, and gives what the check of each function reads of the
	 * program (`IrVerifyProgram.verify`). With `checkBodies` (`CompileOptions.checkIrBody`), each function verified must also
	 * have a body whose layout is consistent (`IrBody.layoutDifference`).
	 */
	public static function prepare(program:IrProgram, checkBodies:Bool, ?flags:Array<Int>,
			?names:compiler.ir.pipeline.IrFunctionIndex, eagerSignatures = false):IrVerifyProgram {
		return IrVerifierDecls.prepare(program, checkBodies, flags, names, eagerSignatures);
	}

	/**
	 * Whether `operation` (without its detail) is one a value array helper declares, which `prepare` checks against its signature
	 * (`verifyValueArrayHelper`).
	 */
	public static function isValueArrayOperation(operation:String):Bool
		return switch operation {
			case ProviderOperation.ValueArrayMethod, ProviderOperation.ValueArrayAllocate,
				ProviderOperation.ValueArrayRetype,
				ProviderOperation.ValueArrayBridgeRead, ProviderOperation.ValueArrayBridgeWrite,
				ProviderOperation.ValueArrayBridgeAccepts: true;
			default: IrValueArrayElements.isBoundary(operation);
		};

	/** Whether `operation` (without its detail) is one an optional value's helper declares (`IrOptionalValueFlow`). */
	public static function isOptionalValueOperation(operation:String):Bool
		return switch operation {
			case ProviderOperation.OptionalCopy, ProviderOperation.OptionalBox, ProviderOperation.OptionalUnbox: true;
			default: false;
		};

	/**
	 * Whether `operation` (without its detail) is one a Dynamic boundary helper declares, which `prepare` checks against its
	 * signature (`verifyDynamicHelper`): the value interface boxes' (`IrValueInterfaceBoxes`), the checked casts'
	 * (`IrCheckedDynamicCasts`), the typed interface dispatch's (`IrTypedDispatch`) and the generic owner erasure's
	 * (`IrGenericOwnerErasure`).
	 */
	public static function isDynamicOperation(operation:String):Bool
		return switch operation {
			case ProviderOperation.CheckedCast, ProviderOperation.InterfaceUnbox, ProviderOperation.InterfaceCast,
				ProviderOperation.InterfaceTypeTest, ProviderOperation.InterfaceBox, ProviderOperation.GenericTypeTest,
				ProviderOperation.TypedDispatchEntry, ProviderOperation.GenericErased,
				ProviderOperation.DynamicDispatch: true;
			default: false;
		};

	/** Counted byte inputs use the integer width declared by the native ABI. */
	public static function validByteInputCount(type:IrType):Bool
		return (switch (type) {
			case I32: true;
			default: false;
		}) || (switch (type) {
			case I64: true;
			default: false;
		});

	static function addSignature(map:SymbolMap<IrSignature>, name:String, arguments:Array<IrType>,
			result:IrType):Void {
		var id = SymbolTable.intern(name);
		if (map.exists(id))
			throw new InternalError('Duplicate IR function "$name"');
		map.set(id, {arguments: arguments, result: result, kind: Ordinary});
	}

	/** The signature of `fn` as a check reads it. */
	public static function signatureOf(fn:IrFunction):IrSignature
		return {arguments: [for (argument in fn.arguments) argument.type], result: fn.result, kind: fn.kind};

	/** Whether two signatures read the same to a check: argument and result types and kind. */
	public static function sameSignature(before:IrSignature, after:IrSignature):Bool
		return IrDeclarationEquality.sameTypes(before.arguments, after.arguments)
			&& IrTypeIdentity.same(before.result, after.result)
			&& compiler.ir.codec.IrFunctionStateEquality.sameKind(before.kind, after.kind);

	/**
	 * What `prepare` reads of a function besides its signature, as the flags of the verification stage's summary of it
	 * (`IrVerifyStage.summarize`), so that a build reads only the functions that have one: a closure cast, a scalar function
	 * (`IrScalarArguments.PREFIX`), a function whose kind `prepare` checks against the lanes, a provider, which may be an inline
	 * enum's escape helper, and a scalar closure helper, a value array helper, a value-lane runtime helper, a Dynamic boundary
	 * helper, an enum helper and an optional or nullable helper, whose declarations `prepare` checks against their signatures, and a
	 * copy in another ABI, whose declaration it checks against its original.
	 */
	public static inline final CLOSURE_CAST = 1;

	public static inline final SCALAR_FUNCTION = 2;
	public static inline final LANE_CHECKED = 4;
	public static inline final PROVIDER = 8;
	public static inline final SCALAR_CLOSURE = 16;
	public static inline final VALUE_ARRAY_HELPER = 32;
	public static inline final VALUE_LANE_RUNTIME = 64;
	public static inline final DYNAMIC_HELPER = 128;
	public static inline final ENUM_HELPER = 256;
	public static inline final OPTIONAL_HELPER = 512;
	public static inline final ABI_COPY = 1024;

	public static function functionFlags(fn:IrFunction):Int {
		var flags = IrFunction.isScalarAbiKind(fn.kind) ? SCALAR_FUNCTION : 0;
		return flags | switch fn.kind {
			case ClosureCast(_): CLOSURE_CAST;
			case EnumTagAdapter(_, _), ValueArraySlot(_, _, _): LANE_CHECKED;
			case Provider(_,
				operation) if (isValueArrayOperation(IrProviders.base(operation))): PROVIDER | VALUE_ARRAY_HELPER;
			case Provider(_, operation) if (isDynamicOperation(IrProviders.base(operation))): PROVIDER | DYNAMIC_HELPER;
			case Provider(_,
				operation) if (isOptionalValueOperation(IrProviders.base(operation))): PROVIDER | OPTIONAL_HELPER;
			case Provider(_, _): PROVIDER;
			case ScalarClosure(_, _): SCALAR_CLOSURE;
			case ValueLaneRuntime(_): VALUE_LANE_RUNTIME;
			case EnumDynamicBox(_, _), EnumDynamicTest(_, _), EnumDynamicEquality(_), EnumDynamicUnbox(_),
				InlineEnumCase(_, _): ENUM_HELPER;
			case OptionalField(_, _, _, _), NullableScalar(_, _): OPTIONAL_HELPER;
			case ScalarArguments(_, _), OptionalScalar(_, _): ABI_COPY;
			default: 0;
		};
	}

	@:processWide("per-thread verification scratch for parallel IR verification")
	static final tlsScratch = new std.thread.ThreadLocal<Null<IrVerifyScratch>>();

	static function verifyScratch():IrVerifyScratch {
		var current = tlsScratch.value;
		if (current == null) {
			current = new IrVerifyScratch();
			tlsScratch.value = current;
		}
		return current;
	}

	/** Releases the calling thread's cached verification scratch buffers. */
	public static function releaseThreadScratch():Void {
		var current = tlsScratch.value;
		if (current != null) {
			current.graph.releaseBody();
			current.handlerGraph.releaseBody();
			tlsScratch.value = null;
		}
	}

	static function expect(body:IrBody, value:IrValueId, type:IrType):Void {
		if (!sameType(body.valueType(value), type))
			throw new InternalError('IR value $value has the wrong type');
	}

	/** Whether two types are the same type, by `IrTypeIdentity.same`, the one structural type equality. */
	public static function isScalarWordCarrier(type:IrType):Bool
		return switch type {
			case RawPtr, TypeRef: true;
			case Abstract(sym) if (sym == IrTypeTools.NATIVE_CALLBACK): true;
			default: false;
		};

	/** Whether `IrOpcode.BitCast` may reinterpret bits from `input` to `output`. */
	public static function isValidBitCast(input:IrType, output:IrType):Bool
		return switch [input, output] {
			case [EnumTag(_), I32] | [I32, EnumTag(_)]: true;
			case [F64, I64] | [I64, F64]: true;
			case [F32, I32] | [I32, F32]: true;
			default: (isScalarWordCarrier(input) && sameType(output, I64))
				|| (sameType(input, I64) && isScalarWordCarrier(output));
		};

	public static inline function sameType(left:IrType, right:IrType):Bool
		return compiler.ir.IrTypeIdentity.same(left, right);

	static function isReference(type:IrType):Bool
		return switch type {
			case Bytes, RawPtr, ManagedBytes, Dyn, SharedRef, Nullable(_), Obj(_), Enum(_), Abstract(_), Virtual(_),
				Structure(_), Array(_), Iterator(_), Function(_, _), TypeRef: true;
			default: false;
		};

	static function isIdentityReference(type:IrType, objects:IrVerifyObjects):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.shape(name);
				object != null && !object.isValue;
			case Bytes, ManagedBytes, Virtual(_), Structure(_), Dyn, SharedRef, Array(_), Iterator(_): true;
			case Nullable(inner): isIdentityReference(inner, objects);
			default: false;
		};

	static function nullableOf(type:IrType):Null<IrType>
		return IrTypeTools.nullableElement(type);

	static function abiCompatible(actual:IrType, expected:IrType):Bool
		return switch expected {
			case Array(Dyn): switch actual {
					case Array(element): isReference(element) || (switch element {
							case EnumTag(_): true;
							default: false;
						});
					default: false;
				};
			case Dyn: isReference(actual);
			default: false;
		};

	/**
	 * Whether a call of the native `name` may define its result at `actual` rather than the declared `expected`: an array
	 * native of references (or of any storage) gives an element or an array at the receiver's own reference type.
	 */
	static function trustedNativeResult(name:String, actual:IrType, expected:IrType):Bool
		return name.startsWith("__array_")
			&& (name.endsWith("_ref") || name.endsWith("_any"))
			&& abiCompatible(actual, expected);

	public static function compatibleType(actual:IrType, expected:IrType,
			objects:compiler.core.Symbol.SymbolMap<IrObject>, interfaces:Map<String, IrInterface>):Bool
		return compatible(actual, expected,
			new IrVerifyObjects(new IrVerifyTable<IrObject>(IrVerifyProgram.OBJECTS, (key:String) -> {
				var id = compiler.core.Symbol.SymbolTable.known(key);
				id.isNone() ? null : objects.get(id);
			}, (key:String) -> {
			var id = compiler.core.Symbol.SymbolTable.known(key);
			!id.isNone() && objects.exists(id);
		})),
			new IrVerifyTable<IrInterface>(IrVerifyProgram.INTERFACES, (key:String) -> interfaces.get(key),
			(key:String) -> interfaces.exists(key)));

	static function compatible(actual:IrType, expected:IrType, objects:IrVerifyObjects,
			interfaces:IrVerifyTable<IrInterface>):Bool {
		if (sameType(actual, expected))
			return true;
		if (abiCompatible(actual, expected))
			return true;
		return switch actual {
			case Obj(actualNameSym): var actualName = actualNameSym.name();
				switch expected {
					case Obj(_):
						var object = objects.shape(actualName);
						if (object == null) false;
						else {
							var base = object.base;
							base != null && compatible(Obj(SymbolTable.intern(base)), expected, objects, interfaces);
						}
					case Dyn: true;
					default: false;
				};
			case Virtual(actualNameSym): var actualName = actualNameSym.name();
				switch expected {
					case Virtual(expectedNameSym): var expectedName = expectedNameSym.name();
						interfaceExtends(actualName, expectedName, interfaces);
					case Dyn: true;
					default: false;
				};
			case Array(actualElement): switch expected {
					case Array(expectedElement): (switch (expectedElement) {
							case Dyn: true;
							default: false;
						}) ? isReference(actualElement) : sameType(actualElement, expectedElement);
					case Dyn: true;
					default: false;
				};
			case Bytes, RawPtr, Function(_, _), Nullable(_), Structure(_): switch expected {
					case Dyn: true;
					default: false;
				};
			default: false;
		};
	}

	static function interfaceExtends(actual:String, expected:String, interfaces:IrVerifyTable<IrInterface>):Bool {
		if (actual == expected)
			return true;
		var declaration = interfaces.get(actual);
		if (declaration == null)
			return false;
		for (base in declaration.bases)
			if (interfaceExtends(base, expected, interfaces))
				return true;
		return false;
	}
}

/**
 * The type and definition site (block id and position) of each value of one function, by value id, in arrays that every function
 * reuses: a verification allocates no table and no record per value. `reset` clears only the ids the last function defined.
 */
/** Per-thread verification scratch owned by `IrVerifier.tlsScratch`. */
@:allow(compiler.ir)
class IrVerifyScratch {
	public final values = new IrVerifyValues();
	public final graph = new IrBodyGraph();
	public final handlerGraph = new IrBodyGraph();
	public final exact = new IrExactTypeFacts();

	public function new() {}
}

class IrVerifyValues {
	var blocks:Array<Int> = [];
	var positions:Array<Int> = [];
	var known:Array<Bool> = [];
	var defined:Array<Int> = [];
	var count = 0;

	public function new() {}

	public function reset():Void {
		for (index in 0...count)
			known[defined[index]] = false;
		count = 0;
	}

	public inline function exists(id:IrValueId):Bool
		return id.exists() && (id:Int) < known.length && known[id];

	public inline function blockOf(id:IrValueId):Int
		return blocks[id];

	public inline function positionOf(id:IrValueId):Int
		return positions[id];

	public function define(id:IrValueId, block:Int, position:Int):Void {
		if (!id.exists())
			throw new InternalError('Invalid IR value id $id');
		if (exists(id))
			throw new InternalError('Duplicate IR value $id');
		while (known.length <= (id:Int)) {
			known.push(false);
			blocks.push(0);
			positions.push(0);
		}
		known[id] = true;
		blocks[id] = block;
		positions[id] = position;
		if (count == defined.length)
			defined.push(id);
		else
			defined[count] = id;
		count++;
	}
}

/**
 * What tells an array of inline value lanes from an ordinary one in a program (its value classes, inline enums and reference
 * natives), and the check that no ordinary array operation of a function addresses one (`IrVerifier.verifyValueArraysLowered`); the
 * value array lowering checks each function it lowers, reading `key` as a fact (`IrArrayFactoryPass`).
 */
class IrValueArrayLanes {
	final valueObjects = new SymbolMap<Bool>();
	final valueEnums = new SymbolMap<Bool>();
	final ordinaryRefNatives = new SymbolMap<Bool>();

	/** By type id: 1 when a lane array, 0 when not, unset when not yet seen. */
	final lanes:Array<Int> = [];
	var frozen = false;

	public function new(program:IrProgram) {
		for (object in program.objects)
			if (object.isValue)
				valueObjects.set(SymbolTable.intern(object.name), true);
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				valueEnums.set(SymbolTable.intern(declaration.name), true);
		for (native in program.natives)
			if (ordinaryRef(native.symbol))
				ordinaryRefNatives.set(SymbolTable.intern(native.name), true);
	}

	/** What the check depends on, as text: the value classes, the inline enums and the reference natives, each sorted. */
	public function key():String
		return sorted(valueObjects.keys()) + ";" + sorted(valueEnums.keys()) + ";" + sorted(ordinaryRefNatives.keys());

	/** Throws when an ordinary array operation of `fn` reads or writes an array of inline value lanes. */
	public function check(fn:IrFunction):Void {
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var invalid = switch body.opcode(row) {
					case IrOpcode.ArrayGet | IrOpcode.ArraySet | IrOpcode.IteratorNew: laneArray(body,
						body.operand(row, 0));
					case IrOpcode.Call:
						var name = body.symbol(row).name, found = false;
						if (IrValueArrayElementRewrite.isLogicalOperation(name))
							throw new InternalError('IR verification failed for ${fn.name}: the value array rewrite left "$name"');
						var nameId = SymbolTable.known(name);
						if (ordinaryRef(name) || (!nameId.isNone() && ordinaryRefNatives.exists(nameId))) {
							// A typed allocation is a native producer's array of the element its descriptor names, which
							// `__value_array_retype` migrates in place: typed as the lane array before it, like the native's result.
							if (body.output(row).exists() && laneArray(body, body.output(row))
								&& ((name.startsWith("__array_alloc_")
								&& name != "__array_alloc_typed_ref")
								|| name.startsWith("__array_concat_")
								|| name.startsWith("__array_splice_")))
								found = true;
							if (!found && body.operandCount(row) > 0 && laneArray(body, body.operand(row, 0)))
								found = true;
							if (!found && name.startsWith("__array_concat_")
								&& body.operandCount(row) > 1 && laneArray(body, body.operand(row, 1)))
								found = true;
						}
						found;
					default: false;
				};
				if (invalid)
					throw new InternalError('IR verification failed for ${fn.name}: ordinary array operation on inline value lanes');
				row = body.nextRow(row);
			}
		}
	}

	/** Pre-populates `lanes` up to `IrTypeIds.given()` so parallel cold workers only read it. */
	public function prepareParallel():Void {
		var total = compiler.ir.IrTypeIds.given();
		lanes.resize(total);
		for (id in 0...total)
			lanes[id] = isLaneArrayType(compiler.ir.IrTypeIds.type(id)) ? 1 : 0;
		frozen = true;
	}

	function isLaneArrayType(type:IrType):Bool
		return switch type {
			case Array(Obj(nameSym)) | Array(Nullable(Obj(nameSym))): var name = nameSym.name();
				var id = SymbolTable.known(name);
				!id.isNone() && valueObjects.exists(id);
			case Array(Enum(nameSym)) | Array(Nullable(Enum(nameSym))): var name = nameSym.name();
				var id = SymbolTable.known(name);
				!id.isNone() && valueEnums.exists(id);
			case Array(EnumTag(_)), Array(Nullable(I32 | I64 | F32 | F64 | Bool)): true;
			default: false;
		};

	function laneArray(body:IrBody, value:IrValueId):Bool {
		var id = body.valueTypeId(value),
			known = id < lanes.length ? lanes[id] : -1;
		if (known < 0) {
			var result = isLaneArrayType(body.valueType(value));
			if (frozen)
				return result;
			known = result ? 1 : 0;
			while (lanes.length <= id)
				lanes.push(-1);
			lanes[id] = known;
		}
		return known == 1;
	}

	static function ordinaryRef(name:String):Bool
		return name.startsWith("__array_") && name.endsWith("_ref");

	static function sorted(keys:SymbolKeyIterator):String {
		var names = [for (id in keys) id.name()];
		std.Comparison.sort(names);
		return names.join(",");
	}
}

/** The check of each function `IrVerifierDecls.inlineEnumChecks` gives, which reads what `context` spells besides the function. */
class IrInlineEnumChecks {
	public final context:String;
	public final check:(IrFunction) -> Void;

	public function new(context:String, @:escaping check:(IrFunction) -> Void) {
		this.context = context;
		this.check = check;
	}
}

/** The functions an edit made join and leave a prepared program (`IrVerifyFunctions.plan`), and the union of their flags. */
typedef IrVerifyEdit = {
	final joined:Array<IrFunction>;
	final left:Array<IrFunction>;
	final flags:Int;

	/** Whether no two of the functions after the edit share a name number (`IrVerifyFunctions.distinct`). */
	final distinct:Bool;
}

/**
 * What a prepared program (`IrVerifyProgram`) holds of its functions: the functions by name, the signatures checks read of them,
 * and the closure casts and lane carrier accessors among them. Each of these is one function's own, so an edit that makes
 * functions join or leave the program, or changes the signatures of some, is taken by forgetting what it held of each function that
 * left and adding each that joined (`plan`, `apply`), when the declarations are the same part by part and no function that joins or
 * leaves is one the program-level checks read by name (`declaredNames`).
 */
@:access(compiler.ir.IrVerifier)
class IrVerifyFunctions {
	/** The program's functions by name. */
	public var index(default, null):compiler.ir.pipeline.IrFunctionIndex;

	/** The program's functions, in its order: a copy, since the program's list may change after it is prepared. */
	var functions:Array<IrFunction>;

	final entryPoint:String;
	final objectList:Array<IrObject>;
	final natives:SymbolMap<IrSignature>;
	final enums:SymbolMap<IrEnum>;
	final enumList:Array<IrEnum>;
	final objectTable:IrObjectTable;
	final laneValues:IrInlineValueLayout;

	/** The signatures checks read, by `SymbolId`, made as they ask, until every one is made by the number of its name (`materialize`). */
	final made = new SymbolMap<IrSignature>();

	/**
	 * Every function's signature by the number of its name (`IrSymbol.functionKey`), once made (`materialize`): a parallel check
	 * only reads it.
	 */
	var madeByKey:Null<Array<Null<IrSignature>>> = null;

	/** By the `SymbolId` of a closure type's text, the function that casts closures to it (`IrVerifierDecls.closureCastKey`). */
	public final closureCasts = new SymbolMap<String>();

	/** By `SymbolId`, each lane carrier accessor and whether it writes (`IrVerifierDecls.carrierSlot`). */
	public final carrierSlots = new SymbolMap<Bool>();

	/** The names `declaredNames` gives, made on the first edit. */
	var declared:Null<SymbolMap<Bool>> = null;

	/** By the number of a name, the last plan that found a function of it held (`plan`). */
	final marks:Array<Int> = [];

	var plans = 0;

	/**
	 * Whether no two of `functions` share a name number: each is then the one the program's index holds of its name, so an edit
	 * that leaves every other in its place is planned from the functions it changed alone (`planChanged`).
	 */
	var distinct:Bool;

	public function new(program:IrProgram, functions:Array<IrFunction>, index:compiler.ir.pipeline.IrFunctionIndex,
			natives:SymbolMap<IrSignature>, enums:SymbolMap<IrEnum>,
			objectTable:IrObjectTable, eagerSignatures:Bool) {
		this.functions = functions.copy();
		this.index = index;
		this.natives = natives;
		this.enums = enums;
		this.objectTable = objectTable;
		entryPoint = program.entryPoint;
		objectList = program.objects;
		enumList = program.enums;
		laneValues = new IrInlineValueLayout(objectTable);
		distinct = distinctKeys(functions);
		// Parallel cold verification reads every signature from a table made up front, so worker threads never write a shared map.
		if (eagerSignatures)
			materialize();
	}

	/** The signature of the function or native `name`, as checks read it, or null. */
	public function signature(name:String):Null<IrSignature> {
		var nameId = SymbolTable.known(name);
		if (!nameId.isNone()) {
			var native = natives.get(nameId);
			if (native != null)
				return native;
		}
		var byKey = madeByKey;
		if (byKey != null) {
			var symbol = compiler.ir.IrSymbol.known(name);
			if (symbol == null)
				return null;
			var key = symbol.givenFunctionKey();
			return key >= 0 && key < byKey.length ? byKey[key] : null;
		}
		if (!nameId.isNone()) {
			var known = made.get(nameId);
			if (known != null)
				return known;
		}
		var fn = index.find(name);
		if (fn == null)
			return null;
		var read = IrVerifier.signatureOf(fn);
		made.set(SymbolTable.intern(name), read);
		return read;
	}

	/** Makes every function's signature, by the number of its name. */
	public function materialize():Void {
		if (madeByKey != null)
			return;
		var table:Array<Null<IrSignature>> = [];
		table.resize(compiler.ir.IrSymbol.functionKeysGiven());
		for (fn in functions)
			table[fn.symbol.functionKey()] = IrVerifier.signatureOf(fn);
		madeByKey = table;
	}

	/** Holds `fn` as the closure cast to its target type when it is one: no two functions may cast to one type. */
	public function addClosureCast(fn:IrFunction):Void {
		var key = IrVerifierDecls.closureCastKey(fn);
		if (key == null)
			return;
		var keyId = SymbolTable.intern(key);
		if (closureCasts.exists(keyId))
			throw new InternalError('Duplicate closure cast for $key');
		closureCasts.set(keyId, fn.name);
	}

	/** Checks `fn` against the lanes (`IrVerifier.LANE_CHECKED`) and holds it when it is a lane carrier accessor. */
	public function addCarrierSlot(fn:IrFunction):Void {
		var writes = IrVerifierDecls.carrierSlot(fn, enumList, objectTable, laneValues);
		if (writes != null)
			carrierSlots.set(SymbolTable.intern(fn.name), writes);
	}

	/**
	 * The names the program-level checks read a function by besides its own checks: the entry point, each value object's
	 * constructor, and each method, whose overrides must agree with its slot's signature. A function of one of them that joins or
	 * leaves makes the program prepared again.
	 */
	function declaredNames():SymbolMap<Bool> {
		var names = declared;
		if (names != null)
			return names;
		names = new SymbolMap<Bool>();
		names.set(SymbolTable.intern(entryPoint), true);
		for (object in objectList) {
			if (object.isValue)
				names.set(SymbolTable.intern(object.name + ".new"), true);
			for (method in object.methods)
				names.set(SymbolTable.intern(method.functionName.name), true);
		}
		declared = names;
		return names;
	}

	/**
	 * The functions of `now`, indexed by `names`, that join the program and those of the program that leave it, a function whose
	 * signature or kind changed doing both; a function whose body alone changed is the same to the program's checks. Null when
	 * the program must be prepared again: two functions share a name, a function that joins or leaves is read by name
	 * (`declaredNames`) or has a native's name, or one that joins fails its own checks or casts to a type another casts to. Holds
	 * nothing new: `apply` does.
	 */
	public function plan(now:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex):Null<IrVerifyEdit> {
		// The column holds the last function of each name, so a function it does not hold shares its name with a later one.
		for (fn in now)
			if (!names.holds(fn))
				return null;
		var distinctNow = distinctKeys(now);
		var stamp = ++plans, joined:Array<IrFunction> = [], left:Array<IrFunction> = [];
		for (fn in functions) {
			var key = fn.symbol.functionKey();
			if (key >= marks.length)
				marks.resize(compiler.ir.IrSymbol.functionKeysGiven());
			marks[key] = stamp;
			var next = names.at(key);
			if (next == fn
				|| (next != null
				&& compiler.ir.reuse.IrWalkTables.sameSignature(fn, next)
				&& compiler.ir.codec.IrFunctionStateEquality.sameKind(fn.kind, next.kind)))
				continue;
			left.push(fn);
			if (next != null)
				joined.push(next);
		}
		for (fn in now) {
			var key = fn.symbol.functionKey();
			if (key >= marks.length || marks[key] != stamp)
				joined.push(fn);
		}
		return settle(joined, left, distinctNow, names);
	}

	/**
	 * `plan` for `now`, which `follows`: what this holds but at the positions `changed`, where a function of the same name number
	 * took another's place (`IrStageRun`). Only those are compared; every other is the one this holds, and the one `names` holds of
	 * its name, since no two share one.
	 */
	public function planChanged(now:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex,
			changed:std.collections.ReadonlyArray<Int>):Null<IrVerifyEdit> {
		var joined:Array<IrFunction> = [], left:Array<IrFunction> = [];
		for (index in changed) {
			var fn = now[index], before = functions[index];
			if (!names.holds(fn) || fn.symbol.functionKey() != before.symbol.functionKey())
				return null;
			if (fn == before
				|| (compiler.ir.reuse.IrWalkTables.sameSignature(before, fn)
				&& compiler.ir.codec.IrFunctionStateEquality.sameKind(before.kind, fn.kind)))
				continue;
			left.push(before);
			joined.push(fn);
		}
		return settle(joined, left, true, names);
	}

	/** Whether `planChanged` may plan `now`: this holds as many functions, no two sharing a name number. */
	public inline function follows(now:Array<IrFunction>):Bool
		return distinct && now.length == functions.length;

	/** Whether no two of `list` share a name number. */
	function distinctKeys(list:Array<IrFunction>):Bool {
		var stamp = ++plans;
		for (fn in list) {
			var key = fn.symbol.functionKey();
			if (key >= marks.length)
				marks.resize(compiler.ir.IrSymbol.functionKeysGiven());
			if (marks[key] == stamp)
				return false;
			marks[key] = stamp;
		}
		return true;
	}

	/** The edit of `plan` and `planChanged` once its functions are known: null when the program must be prepared again. */
	function settle(joined:Array<IrFunction>, left:Array<IrFunction>, distinctNow:Bool,
			names:compiler.ir.pipeline.IrFunctionIndex):Null<IrVerifyEdit> {
		var flags = 0, declaredNames = declaredNames(), casts:Null<SymbolMap<Bool>> = null;
		for (fn in left) {
			var fnId = SymbolTable.known(fn.name);
			if (!fnId.isNone() && declaredNames.exists(fnId))
				return null;
			flags |= IrVerifier.functionFlags(fn);
		}
		try {
			for (fn in joined) {
				var fnId = SymbolTable.known(fn.name);
				if (!fnId.isNone() && (declaredNames.exists(fnId) || natives.exists(fnId)))
					return null;
				var own = IrVerifier.functionFlags(fn);
				flags |= own;
				var castTo = IrVerifierDecls.closureCastKey(fn);
				if (castTo != null) {
					var castId = SymbolTable.intern(castTo);
					var holder = closureCasts.get(castId);
					if ((holder != null && !leaves(left, holder)) || (casts != null && casts.exists(castId)))
						return null;
					if (casts == null)
						casts = new SymbolMap<Bool>();
					casts.set(castId, true);
				}
				IrVerifierDecls.checkHelper(fn, own, objectTable, enums, names);
				if (own & IrVerifier.LANE_CHECKED != 0)
					IrVerifierDecls.carrierSlot(fn, enumList, objectTable, laneValues);
			}
		} catch (_:InternalError)
			return null;
		return {
			joined: joined,
			left: left,
			flags: flags,
			distinct: distinctNow
		};
	}

	static function leaves(left:Array<IrFunction>, name:String):Bool {
		for (fn in left)
			if (fn.name == name)
				return true;
		return false;
	}

	/**
	 * Holds `now`, indexed by `names`, after `edit`, its plan (`plan`, or `planChanged` for the positions `changed`): forgets each
	 * function that left, then adds each that joined.
	 */
	public function apply(edit:IrVerifyEdit, now:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex,
			?changed:std.collections.ReadonlyArray<Int>):Void {
		var byKey = madeByKey;
		for (fn in edit.left) {
			var fnId = SymbolTable.known(fn.name);
			if (!fnId.isNone()) {
				made.remove(fnId);
				carrierSlots.remove(fnId);
			}
			var key = fn.symbol.functionKey();
			if (byKey != null && key < byKey.length)
				byKey[key] = null;
			var castTo = IrVerifierDecls.closureCastKey(fn);
			if (castTo != null) {
				var castId = SymbolTable.known(castTo);
				if (!castId.isNone() && closureCasts.get(castId) == fn.name)
					closureCasts.remove(castId);
			}
		}
		if (changed != null)
			for (position in changed)
				functions[position] = now[position];
		else
			functions = now.copy();
		distinct = edit.distinct;
		index = names;
		for (fn in edit.joined) {
			if (byKey != null) {
				var key = fn.symbol.functionKey();
				if (key >= byKey.length)
					byKey.resize(compiler.ir.IrSymbol.functionKeysGiven());
				byKey[key] = IrVerifier.signatureOf(fn);
			}
			addClosureCast(fn);
			if (IrVerifier.functionFlags(fn) & IrVerifier.LANE_CHECKED != 0)
				addCarrierSlot(fn);
		}
	}

	/**
	 * What differs between what this holds, kept across edits (`apply`), and what `fresh` holds, prepared from the program after
	 * them, or null: a signature this made, every signature when this made them all, a closure cast or a lane carrier accessor.
	 */
	public function differenceFrom(fresh:IrVerifyFunctions):Null<String> {
		for (id => kept in made) {
			var name = id.name(), now = fresh.signature(name);
			if (now == null || !IrVerifier.sameSignature(kept, now))
				return 'the signature of $name';
		}
		var byKey = madeByKey;
		if (byKey != null) {
			fresh.materialize();
			var other = fresh.madeByKey, count = byKey.length;
			if (other != null && other.length > count)
				count = other.length;
			for (key in 0...count) {
				var kept = key < byKey.length ? byKey[key] : null,
					now = other != null && key < other.length ? other[key] : null;
				if (kept == null ? now != null : now == null || !IrVerifier.sameSignature(kept, now))
					return 'the signature of ${compiler.ir.IrSymbol.ofFunctionKey(key).name}';
			}
		}
		var castTo = firstDifferent(closureCasts, fresh.closureCasts);
		if (castTo != null)
			return 'the closure cast to $castTo';
		var slot = firstDifferent(carrierSlots, fresh.carrierSlots);
		return slot == null ? null : 'the lane carrier accessor $slot';
	}

	/** A key whose value differs between `here` and `there`, or that only one holds, or null. */
	static function firstDifferent<V>(here:SymbolMap<V>, there:SymbolMap<V>):Null<String> {
		for (key => value in here) {
			var other = there.get(key);
			if (!there.exists(key) || other == null || other != value)
				return key.name();
		}
		for (key in there.keys())
			if (!here.exists(key))
				return key.name();
		return null;
	}
}

/**
 * What the check of each function reads of the program (`IrVerifier.prepare`): its tables, each a kind of fact (`SIGNATURES` to
 * `CLOSURE_CASTS`, `CLASS_IDS`), and the inline enum check, whose context is one fact (`INLINE_ENUMS`). A check reads a table only through
 * `get` and `exists`, recorded as reads of the session's facts when a reader is given (`IrVerifyStage`).
 */
@:access(compiler.ir.IrVerifier)
class IrVerifyProgram {
	public static inline final SIGNATURES = 0;
	public static inline final OBJECTS = 1;
	public static inline final INTERFACES = 2;
	public static inline final ENUMS = 3;
	public static inline final GLOBALS = 4;
	public static inline final SCALAR_FUNCTIONS = 5;
	public static inline final CARRIER_SLOTS = 6;
	public static inline final PHYSICAL_VALUES = 7;
	public static inline final CLOSURE_CASTS = 8;
	public static inline final INLINE_ENUMS = 9;
	public static inline final CLASS_IDS = 10;

	/** A class but for its fields (`IrObjectTools.sameBesideFields`): what a check that names the fields it reads reads of it. */
	public static inline final OBJECT_SHAPES = 11;

	/** A field a class declares itself, by the class's name, `IrVerifyObjects.FIELD_OF` and the field's. */
	public static inline final OBJECT_FIELDS = 12;

	final checkBodies:Bool;

	/** Made again when a provider, which may be an inline enum's escape helper, joins or leaves (`update`). */
	public var inlineEnums(default, null):Null<IrInlineEnumChecks>;

	/** What the program holds of its functions, whose signatures `signatures` reads. */
	final held:IrVerifyFunctions;

	final signatures:IrVerifyTable<IrSignature>;
	final objects:IrVerifyTable<IrObject>;

	/** `objects`, as the checks of a function read it. */
	final objectReads:IrVerifyObjects;
	final interfaces:IrVerifyTable<IrInterface>;
	final enums:IrVerifyTable<IrEnum>;
	final globals:IrVerifyTable<IrType>;
	final scalarFunctions:IrVerifyTable<Bool>;
	final carrierSlots:IrVerifyTable<Bool>;
	final physicalValues:IrVerifyTable<Bool>;
	final closureCasts:IrVerifyTable<String>;

	/** A class's id where ids are the program's (`IrClassIdState.ofProgram`), else none: what proves an exact cast by id. */
	final classIds:IrVerifyTable<Int>;

	/** Whether the enum named has tag storage, read through `enums` so that a function's check depends on that enum's entry. */
	final isTag:(String) -> Bool;

	public function new(checkBodies:Bool, inlineEnums:Null<IrInlineEnumChecks>, held:IrVerifyFunctions,
			signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyTable<IrObject>, interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>,
			globals:IrVerifyTable<IrType>, scalarFunctions:IrVerifyTable<Bool>, carrierSlots:IrVerifyTable<Bool>,
			physicalValues:IrVerifyTable<Bool>, closureCasts:IrVerifyTable<String>, classIds:IrVerifyTable<Int>) {
		this.checkBodies = checkBodies;
		this.inlineEnums = inlineEnums;
		this.held = held;
		this.signatures = signatures;
		this.objects = objects;
		objectReads = new IrVerifyObjects(objects);
		this.interfaces = interfaces;
		this.enums = enums;
		this.globals = globals;
		this.scalarFunctions = scalarFunctions;
		this.carrierSlots = carrierSlots;
		this.physicalValues = physicalValues;
		this.closureCasts = closureCasts;
		this.classIds = classIds;
		isTag = name -> {
			var declaration = enums.get(name);
			declaration != null && IrEnumTagStorage.eligible(declaration);
		};
	}

	/** Prepares tables and per-thread reader dispatch for parallel memoized verification. */
	public function prepareParallel():Void {
		held.materialize();
		held.index.materialize();
		signatures.useTlsReader = true;
		objects.useTlsReader = true;
		interfaces.useTlsReader = true;
		enums.useTlsReader = true;
		globals.useTlsReader = true;
		scalarFunctions.useTlsReader = true;
		carrierSlots.useTlsReader = true;
		physicalValues.useTlsReader = true;
		closureCasts.useTlsReader = true;
		classIds.useTlsReader = true;
	}

	/** Whether the last `update` compared the functions that changed alone (`IrVerifyFunctions.planChanged`). */
	public var updatedByChanges(default, null) = false;

	/**
	 * Holds `functions`, the program's after an edit that left its declarations the same part by part (`IrVerifyAnswers`): `held`
	 * forgets the functions that left and adds those that joined (`IrVerifyFunctions.plan`; given the positions `changed` since the
	 * functions it holds, `planChanged`, which compares those alone), and the inline enum checks are made again when a provider
	 * joined or left. Gives the functions that joined and left, or null when it cannot, holding what it held: the program is
	 * prepared again then, which gives the same error a fresh one would.
	 */
	public function update(program:IrProgram, functions:Array<IrFunction>, names:compiler.ir.pipeline.IrFunctionIndex,
			?changed:std.collections.ReadonlyArray<Int>):Null<IrVerifyEdit> {
		// Told what changed since the functions it holds (`IrStageRun`), it compares those alone.
		var byChanges = changed != null && held.follows(functions) ? changed : null;
		var edit = byChanges != null ? held.planChanged(functions, names, byChanges) : held.plan(functions, names);
		if (edit == null)
			return null;
		var enumChecks = inlineEnums;
		if (enumChecks != null && edit.flags & IrVerifier.PROVIDER != 0)
			try {
				enumChecks = IrVerifierDecls.inlineEnumChecks(program);
			} catch (_:InternalError)
				return null;
		held.apply(edit, functions, names, byChanges);
		updatedByChanges = byChanges != null;
		inlineEnums = enumChecks;
		readThrough(null);
		signatures.useTlsReader = false;
		objects.useTlsReader = false;
		interfaces.useTlsReader = false;
		enums.useTlsReader = false;
		globals.useTlsReader = false;
		scalarFunctions.useTlsReader = false;
		carrierSlots.useTlsReader = false;
		physicalValues.useTlsReader = false;
		closureCasts.useTlsReader = false;
		classIds.useTlsReader = false;
		return edit;
	}

	/** Records the tables' reads in `reader` from here on (`IrVerifyTable.get`). */
	public function readThrough(reader:Null<compiler.ir.reuse.IrFactReader>):Void {
		signatures.reader = reader;
		objects.reader = reader;
		interfaces.reader = reader;
		enums.reader = reader;
		globals.reader = reader;
		scalarFunctions.reader = reader;
		carrierSlots.reader = reader;
		physicalValues.reader = reader;
		closureCasts.reader = reader;
		classIds.reader = reader;
	}

	/**
	 * The function whose name's number is `key` (`IrSymbol.functionKey`), whose signature a read of the name in `SIGNATURES` gets;
	 * null for a native or no declaration.
	 */
	public function functionAt(key:Int):Null<IrFunction>
		return held.index.at(key);

	/** What a read of `key` gets in each table, as the fact's answer (`IrVerifyAnswers.settle`). */
	public function signature(key:String):Null<IrSignature>
		return signatures.answer(key);

	public function object(key:String):Null<IrObject>
		return objects.answer(key);

	/** The answer of the field fact `key` (`IrVerifyProgram.OBJECT_FIELDS`). */
	public function objectField(key:String):Null<IrObjectField> {
		var parts = key.splitOnceLast(IrVerifyObjects.FIELD_OF) ?? {before: "", after: key};
		return compiler.ir.Ir.IrObjectTools.declaredField(objects.answer(parts.before), parts.after);
	}

	public function interfaceAnswer(key:String):Null<IrInterface>
		return interfaces.answer(key);

	public function enumAnswer(key:String):Null<IrEnum>
		return enums.answer(key);

	public function global(key:String):Null<IrType>
		return globals.answer(key);

	public function classId(key:String):Null<Int>
		return classIds.answer(key);

	/** A read of `key` in `SCALAR_FUNCTIONS`, `CARRIER_SLOTS` or `PHYSICAL_VALUES`. */
	public function flag(kind:Int, key:String):Null<Bool>
		return switch kind {
			case SCALAR_FUNCTIONS: scalarFunctions.answer(key);
			case CARRIER_SLOTS: carrierSlots.answer(key);
			case _: physicalValues.answer(key);
		};

	/** A read of `key` in `CLOSURE_CASTS`, or the inline enum check's context (`INLINE_ENUMS`). */
	public function text(kind:Int, key:String):Null<String> {
		var enumChecks = inlineEnums;
		return kind == CLOSURE_CASTS ? closureCasts.answer(key) : enumChecks == null ? null : enumChecks.context;
	}

	/**
	 * What differs between this program, kept across an edit (`update`), and `fresh`, prepared from the program after it, or null:
	 * the inline enum checks' context and what each holds of the functions (`IrVerifyFunctions.differenceFrom`). The declarations'
	 * tables are made from declarations the same part by part.
	 */
	public function differenceFrom(fresh:IrVerifyProgram):Null<String> {
		var here = inlineEnums, there = fresh.inlineEnums;
		if (here == null ? there != null : there == null || here.context != there.context)
			return 'the inline enum checks read ${here == null ? "nothing" : here.context}, '
				+ 'not ${there == null ? "nothing" : there.context}';
		return held.differenceFrom(fresh.held);
	}

	/** Checks `fn` against the program. */
	public function verify(fn:IrFunction):Void {
		try {
			IrEnumTagStorage.verifyFunction(fn, isTag);
			IrVerifierBody.verifyFunction(fn, signatures, objectReads, interfaces, enums, globals, scalarFunctions,
				carrierSlots,
				physicalValues, closureCasts, classIds);
			if (checkBodies) {
				var layout = fn.encodedBody().layoutDifference();
				if (layout != null)
					throw new InternalError('IR body layout: $layout');
			}
		} catch (error:InternalError)
			throw new InternalError('IR verification failed for ${fn.name}: ${error.message}', error.span);
	}
}

/**
 * A program table as the function-level verifier sees it: `get` and `exists` only, each a read of the fact of the table's kind and
 * the key when a reader records them (`IrVerifyProgram.readThrough`). A table has no way to iterate, so a function's check cannot
 * read what it did not record.
 */
class IrVerifyTable<V> {
	final read:(String) -> Null<V>;
	final has:(String) -> Bool;
	final readById:Null<(SymbolId) -> Null<V>>;
	final kind:Int;

	@:threadScoped("per-thread IrFactReader for parallel memoized IR verification, cleared when the verification stage finishes")
	public static final threadReader = new std.thread.ThreadLocal<Null<compiler.ir.reuse.IrFactReader>>();

	public var reader:Null<compiler.ir.reuse.IrFactReader> = null;
	public var useTlsReader:Bool = false;

	public function new(kind:Int, @:escaping read:(String) -> Null<V>, @:escaping has:(String) -> Bool,
			@:escaping ?readById:(SymbolId) -> Null<V>) {
		this.kind = kind;
		this.read = read;
		this.has = has;
		this.readById = readById;
	}

	public function get(key:String):Null<V> {
		var recording = useTlsReader ? threadReader.value : reader;
		if (recording != null)
			recording.read(kind, key);
		return read(key);
	}

	/** Fast `SymbolId` lookup (zero string hashing when `readById` is backed by `SymbolMap`). */
	public inline function getById(id:SymbolId):Null<V> {
		var recording = useTlsReader ? threadReader.value : reader;
		if (recording != null)
			recording.read(kind, id.name());
		var byId = readById;
		return byId != null ? byId(id) : read(id.name());
	}

	public function exists(key:String):Bool {
		var recording = useTlsReader ? threadReader.value : reader;
		if (recording != null)
			recording.read(kind, key);
		return read(key) != null || has(key);
	}

	/** What a read of `key` gets, as the fact's answer. */
	public function answer(key:String):Null<V>
		return read(key);

	/** `answer`, by the key's symbol. */
	public inline function answerById(id:SymbolId):Null<V> {
		var byId = readById;
		return byId != null ? byId(id) : read(id.name());
	}

	/** Whether the table knows `key`, as `exists` tells it, without recording a read. */
	public function knows(key:String):Bool
		return read(key) != null || has(key);

	/** The reader a read is recorded in now, or null. */
	public inline function recording():Null<compiler.ir.reuse.IrFactReader>
		return useTlsReader ? threadReader.value : reader;
}

/**
 * The program's objects as the checks of a function read them: a class but for its fields (`IrVerifyProgram.OBJECT_SHAPES`), and
 * the fields a check names, each a fact of its own (`OBJECT_FIELDS`). A function so checked is not checked again when a class it
 * uses gains a field. A check that reads a class's fields as a whole reads `whole`.
 */
class IrVerifyObjects {
	/** Between a class's name and a field's in a field fact's key: no name holds a space. */
	public static inline final FIELD_OF = " ";

	public final whole:IrVerifyTable<IrObject>;

	public function new(whole:IrVerifyTable<IrObject>)
		this.whole = whole;

	/** The class `key`, of which the caller reads no field. */
	public function shape(key:String):Null<IrObject> {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_SHAPES, key);
		return whole.answer(key);
	}

	/** `shape`, by the class's symbol. */
	public function shapeById(id:SymbolId):Null<IrObject> {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_SHAPES, id.name());
		return whole.answerById(id);
	}

	/** Whether the program declares the class `key`. */
	public function declared(key:String):Bool {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_SHAPES, key);
		return whole.knows(key);
	}

	/** The field `name` that `object`, read as a shape, declares itself, or null. */
	public function field(object:IrObject, name:String):Null<IrObjectField> {
		var recording = whole.recording();
		if (recording != null)
			recording.read(IrVerifyProgram.OBJECT_FIELDS, object.name + FIELD_OF + name);
		return compiler.ir.Ir.IrObjectTools.declaredField(object, name);
	}
}
