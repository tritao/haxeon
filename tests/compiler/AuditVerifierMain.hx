import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrReferenceIdentity;
import compiler.ir.IrSymbol;
import compiler.ir.IrVerifier;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.nullability.IrOptionalScalarFlow;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrScalarWordBits;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.passes.values.IrValueLaneRuntime;

class AuditVerifierMain {
	static function verifyLaneArrayInvariant():Void {
		function make(operation:String, element:IrType, valueObject:Bool):IrProgram {
			var builder = new IrBuilder(),
				array = builder.argument("array", Array(element)),
				index = builder.constInt(0),
				value = builder.argument("value", element),
				out = new IrValue(1000, "out", element),
				where = IrPosition.generated("lane-verifier-test");
			switch operation {
				case "get":
					builder.rowsIn(builder.currentBlock()).binary(IrOpcode.ArrayGet, out, array, index, where);
				case "set":
					builder.rowsIn(builder.currentBlock()).store(IrOpcode.ArraySet, [array, index, value], 0, where);
				case "iterator":
					builder.rowsIn(builder.currentBlock())
						.unary(IrOpcode.IteratorNew, new IrValue(1001, "iterator", Iterator(element)), array, where);
				case "push":
					builder.rowsIn(builder.currentBlock()).call(IrOpcode.Call, new IrValue(1002, "length", I32), null,
						[array, value], IrSymbol.of("__array_push_ref").id, where);
				case "alias":
					builder.rowsIn(builder.currentBlock()).call(IrOpcode.Call, new IrValue(1002, "length", I32), null,
						[array, value], IrSymbol.of("$aliased-push").id, where);
				case "concat-second":
					var dynamicArray = builder.argument("dynamic", Array(Dyn));
					builder.rowsIn(builder.currentBlock()).call(IrOpcode.Call, new IrValue(1003, "array", Array(Dyn)),
						null,
						[dynamicArray, array], IrSymbol.of("__array_concat_ref").id, where);
				default:
					throw 'Unknown test operation $operation';
			}
			builder.returnValue(builder.constInt(0));
			var program = new IrProgram("main");
			program.natives.push({
				name: "$aliased-push",
				library: "haxeon_runtime",
				symbol: "__array_push_ref",
				arguments: [Array(element), element],
				result: I32
			});
			program.objects.push({
				name: "S",
				isValue: valueObject,
				base: null,
				interfaces: [],
				fields: [],
				methods: []
			});
			program.functions.push(builder.finish("main", I32, Ordinary));
			return program;
		}
		for (operation in ["get", "set", "iterator", "push", "alias", "concat-second"]) {
			for (element in [Obj(SymbolTable.intern("S")), Nullable(Obj(SymbolTable.intern("S")))]) {
				var rejected = false;
				try
					IrVerifier.verifyValueArraysLowered(make(operation, element, true))
				catch (error:InternalError) {
					if (error.message.indexOf("ordinary array operation on inline value lanes") < 0)
						throw error;
					rejected = true;
				}
				if (!rejected)
					throw 'Verifier accepted $operation on $element lanes';
			}
			IrVerifier.verifyValueArraysLowered(make(operation, Obj(SymbolTable.intern("S")), false));
			IrVerifier.verifyValueArraysLowered(make(operation, Dyn, true));
		}
	}

	/** A scalar closure helper with this signature and declaration, its body only returning a constant of its result type. */
	static function scalarClosureHelper(name:String, arguments:Array<IrType>, result:IrType,
			kind:IrFunctionKind):IrFunction {
		var builder = new IrBuilder();
		for (index in 0...arguments.length)
			builder.argument('argument$index', arguments[index]);
		builder.returnValue(switch result {
			case Void: builder.constVoid();
			case Bool: builder.constBool(false);
			case I32: builder.constInt(0);
			default: builder.constNull(result);
		});
		return builder.finish(name, result, kind);
	}

	/** The declared value-lane runtime helpers: every role verifies with its exact signature, and malformed ones are rejected. */
	static function verifyValueLaneRuntimeDeclarations():Void {
		var array:IrType = Array(Dyn);
		function program(helpers:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			made.functions.push(scalarClosureHelper("main", [], I32, Ordinary));
			for (helper in helpers)
				made.functions.push(helper);
			return made;
		}
		IrVerifier.verify(program([
			scalarClosureHelper("capacity-for", [array, I32], I32, ValueLaneRuntime(CapacityFor)),
			scalarClosureHelper("reserve", [array, I32], Void, ValueLaneRuntime(Reserve)),
			scalarClosureHelper("prepare-write", [array, I32, Bool, Bool], I32, ValueLaneRuntime(PrepareWrite)),
			scalarClosureHelper("clear-element", [array, I32], Void, ValueLaneRuntime(ClearElement)),
			scalarClosureHelper("clear-range", [array, I32, I32], Void, ValueLaneRuntime(ClearRange)),
			scalarClosureHelper("move", [array, I32, array, I32, I32], Void, ValueLaneRuntime(Move)),
			scalarClosureHelper("resize", [array, I32], Void, ValueLaneRuntime(Resize)),
			scalarClosureHelper("insert", [array, I32], I32, ValueLaneRuntime(Insert)),
			scalarClosureHelper("remove-at", [array, I32], Void, ValueLaneRuntime(RemoveAt)),
			scalarClosureHelper("copy", [array], array, ValueLaneRuntime(Copy)),
			scalarClosureHelper("slice", [array, I32, I32], array, ValueLaneRuntime(Slice)),
			scalarClosureHelper("concat", [array, array], array, ValueLaneRuntime(Concat)),
			scalarClosureHelper("splice", [array, I32, I32], array, ValueLaneRuntime(Splice)),
			scalarClosureHelper("reverse", [array], Void, ValueLaneRuntime(Reverse))
		]));
		for (malformed in [
			scalarClosureHelper("capacity-for", [array, I32], Void, ValueLaneRuntime(CapacityFor)),
			scalarClosureHelper("prepare-write", [array, I32, Bool], I32, ValueLaneRuntime(PrepareWrite)),
			scalarClosureHelper("move", [array, I32, I32, I32, I32], Void, ValueLaneRuntime(Move)),
			scalarClosureHelper("copy", [Array(I32)], array, ValueLaneRuntime(Copy)),
			scalarClosureHelper("concat", [array], array, ValueLaneRuntime(Concat)),
			scalarClosureHelper("reverse", [array, I32], Void, ValueLaneRuntime(Reverse))
		])
			rejected(program([malformed]),
				'Invalid value-lane runtime helper "${malformed.name}": its signature does not fit its role');
	}

	/** The declared scalar closure helpers: a program of each role verifies, and each malformed declaration is rejected. */
	static function verifyScalarClosureDeclarations():Void {
		var callable:IrType = Function([I32], I32), erased:IrType = Function([Dyn], Dyn);
		function program(helpers:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			for (environment in [
				{name: "erased-environment", closure: callable},
				{name: "restored-environment", closure: erased}
			])
				made.objects.push({
					name: environment.name,
					isValue: false,
					base: null,
					interfaces: [],
					methods: [],
					fields: [{name: "closure", type: environment.closure}]
				});
			made.functions.push(scalarClosureHelper("main", [], I32, Ordinary));
			for (helper in helpers)
				made.functions.push(helper);
			return made;
		}
		IrVerifier.verify(program([
			scalarClosureHelper("check", [Dyn], Bool, ScalarClosure(callable, SignatureCheck)),
			scalarClosureHelper("erase", [callable], erased, ScalarClosure(callable, Erase)),
			scalarClosureHelper("erase-nullable", [Nullable(callable)], Nullable(erased),
				ScalarClosure(Nullable(callable), Erase)),
			scalarClosureHelper("restore", [Dyn], callable, ScalarClosure(callable, Restore)),
			scalarClosureHelper("restore-nullable", [Dyn], Nullable(callable),
				ScalarClosure(Nullable(callable), Restore)),
			scalarClosureHelper("erased-call", [Obj(SymbolTable.intern("erased-environment")), Dyn], Dyn,
				ScalarClosure(callable, ErasedCall)),
			scalarClosureHelper("restored-call", [Obj(SymbolTable.intern("restored-environment")), I32], I32,
				ScalarClosure(callable, RestoredCall))
		]));
		for (malformed in [
			{
				helper: scalarClosureHelper("check", [Dyn], I32, ScalarClosure(callable, SignatureCheck)),
				expected: "a signature check takes"
			},
			{
				helper: scalarClosureHelper("erase", [callable], callable, ScalarClosure(callable, Erase)),
				expected: "an erasure takes"
			},
			{
				helper: scalarClosureHelper("erase", [callable], Nullable(erased), ScalarClosure(callable, Erase)),
				expected: "an erasure takes"
			},
			{
				helper: scalarClosureHelper("restore", [callable], callable, ScalarClosure(callable, Restore)),
				expected: "a restoration takes"
			},
			{
				helper: scalarClosureHelper("erase", [Dyn], Dyn, ScalarClosure(I32, Erase)),
				expected: "its closure type is not a function type"
			},
			{
				helper: scalarClosureHelper("check", [Dyn], Bool, ScalarClosure(Nullable(callable), SignatureCheck)),
				expected: "only erasures and restorations"
			},
			{
				helper: scalarClosureHelper("erased-call", [Obj(SymbolTable.intern("erased-environment"))], Dyn,
					ScalarClosure(callable, ErasedCall)),
				expected: "an erased call takes"
			},
			{
				helper: scalarClosureHelper("erased-call", [Obj(SymbolTable.intern("restored-environment")), I32], Dyn,
					ScalarClosure(callable, ErasedCall)),
				expected: "an erased call takes"
			},
			{
				helper: scalarClosureHelper("restored-call", [Obj(SymbolTable.intern("erased-environment")), I32], I32,
					ScalarClosure(callable, RestoredCall)),
				expected: "a restored call takes"
			}
		])
			rejected(program([malformed.helper]), "Invalid scalar closure helper \"" + malformed.helper.name + "\": "
				+ malformed.expected);
	}

	/** The declared value array helpers: a program of each operation verifies, and each malformed declaration is rejected. */
	static function verifyValueArrayDeclarations():Void {
		var element:IrType = Obj(SymbolTable.intern("P")),
			array:IrType = Array(element),
			optional:IrType = Nullable(Obj(SymbolTable.intern("P"))),
			optionalArray:IrType = Array(optional),
			wrapper:IrType = Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName("P")));
		function helper(name:String, arguments:Array<IrType>, result:IrType, subject:IrType,
				operation:ProviderOperation):IrFunction {
			var builder = new IrBuilder();
			for (index in 0...arguments.length)
				builder.argument('argument$index', arguments[index]);
			builder.returnValue(switch result {
				case Void: builder.constVoid();
				case Bool: builder.constBool(false);
				case I32: builder.constInt(0);
				default: builder.constNull(result);
			});
			return builder.finish(name, result, Provider(subject, operation));
		}
		function program(helpers:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			for (name in ["P", IrOptionalScalarFlow.wrapperName("P")])
				made.objects.push({
					name: name,
					isValue: false,
					base: null,
					interfaces: [],
					methods: [],
					fields: []
				});
			var main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			for (extra in helpers)
				made.functions.push(extra);
			return made;
		}
		IrVerifier.verify(program([
			helper("get", [array, I32], element, element, ProviderOperation.ValueArrayGet),
			helper("set", [array, I32, element], Void, element, ProviderOperation.ValueArraySet),
			helper("push", [array, element], I32, element, ProviderOperation.ValueArrayPush),
			helper("insert", [array, I32, element], Void, element, ProviderOperation.ValueArrayInsert),
			helper("unshift", [array, element], I32, element, ProviderOperation.ValueArrayUnshift),
			helper("pop", [array], element, element, ProviderOperation.ValueArrayPop),
			helper("shift", [array], element, element, ProviderOperation.ValueArrayShift),
			helper("next", [Iterator(element)], element, element, ProviderOperation.ValueArrayIteratorNext),
			helper("optional-get", [optionalArray, I32], wrapper, optional, ProviderOperation.ValueArrayOptionalGet),
			helper("optional-set", [optionalArray, I32, wrapper], Void, optional,
				ProviderOperation.ValueArrayOptionalSet),
			helper("optional-push", [optionalArray, wrapper], I32, optional, ProviderOperation.ValueArrayOptionalPush),
			helper("optional-pop", [optionalArray], wrapper, optional, ProviderOperation.ValueArrayOptionalPop),
			helper("place-read", [array, I32], I32, element,
				ProviderOperations.detailed(ProviderOperation.ValueArrayPlaceRead, "place-read")),
			helper("place-write", [array, I32, I32], Void, element,
				ProviderOperations.detailed(ProviderOperation.ValueArrayPlaceWrite, "place-write")),
			helper("method", [array, I32, I32], I32, element,
				ProviderOperations.detailed(ProviderOperation.ValueArrayMethod, "method")),
			helper("allocate", [I32], array, element, ProviderOperation.ValueArrayAllocate),
			helper("retype", [Array(Dyn)], array, element, ProviderOperation.ValueArrayRetype),
			helper("bridge-read", [array, I32], Dyn, element, ProviderOperation.ValueArrayBridgeRead),
			helper("bridge-write", [array, I32, Dyn, Bool], Void, element, ProviderOperation.ValueArrayBridgeWrite),
			helper("bridge-accepts", [Dyn], Bool, element, ProviderOperation.ValueArrayBridgeAccepts)
		]));
		final misfit = "its signature does not fit its operation";
		for (malformed in [
			{helper: helper("get", [array, Dyn], element, element, ProviderOperation.ValueArrayGet), expected: misfit},
			{
				helper: helper("get", [Array(I32), I32], element, element, ProviderOperation.ValueArrayGet),
				expected: misfit
			},
			{
				helper: helper("set", [array, I32, element], I32, element, ProviderOperation.ValueArraySet),
				expected: misfit
			},
			{helper: helper("pop", [array], Void, element, ProviderOperation.ValueArrayPop), expected: misfit},
			{helper: helper("push", [array], I32, element, ProviderOperation.ValueArrayPush), expected: misfit},
			{
				helper: helper("next", [array], element, element, ProviderOperation.ValueArrayIteratorNext),
				expected: misfit
			},
			{
				helper: helper("optional-get", [optionalArray, I32], optional, optional,
					ProviderOperation.ValueArrayOptionalGet),
				expected: misfit
			},
			{
				helper: helper("optional-get", [array, I32], wrapper, element, ProviderOperation.ValueArrayOptionalGet),
				expected: "an optional boundary serves an array of optional value objects"
			},
			{
				helper: helper("method", [array], I32, element,
					ProviderOperations.detailed(ProviderOperation.ValueArrayMethod, "method")),
				expected: misfit
			},
			{
				helper: helper("allocate", [I32], Array(Dyn), element, ProviderOperation.ValueArrayAllocate),
				expected: misfit
			},
			{helper: helper("retype", [array], array, element, ProviderOperation.ValueArrayRetype), expected: misfit},
			{
				helper: helper("bridge-write", [array, I32, Dyn], Void, element,
					ProviderOperation.ValueArrayBridgeWrite),
				expected: misfit
			},
			{
				helper: helper("bridge-accepts", [I32], Bool, element, ProviderOperation.ValueArrayBridgeAccepts),
				expected: misfit
			}
		])
			rejected(program([malformed.helper]), "Invalid value array helper \"" + malformed.helper.name + "\": "
				+ malformed.expected);
	}

	/**
	 * The lane runtime's declarations: its program verifies, each function declares a distinct role and each primitive is found by its
	 * runtime symbol, and a primitive whose signature does not fit its operation is rejected.
	 */
	static function verifyLaneRuntimeDeclarations():Void {
		var runtime = IrValueLaneRuntime.program(), declared:Map<String, Bool> = [];
		for (fn in runtime.functions)
			switch fn.kind {
				case ValueLaneRuntime(role):
					var text = IrValueLaneRuntime.roleName(role);
					if (declared.exists(text) || fn.name != IrValueLaneRuntime.name(role))
						throw 'Lane runtime function ${fn.name} does not declare its own role';
					declared.set(text, true);
				default: throw 'Lane runtime function ${fn.name} declares no role';
			}
		for (role in [
			CapacityFor, Reserve, PrepareWrite, ClearElement, ClearRange, Move, Resize, Insert, RemoveAt, Copy, Slice,
			Concat,
			Splice, Reverse
		])
			if (!declared.exists(IrValueLaneRuntime.roleName(role)))
				throw 'The lane runtime makes no function of role $role';
		for (native in runtime.natives) {
			var operation = IrValueLaneRuntime.storageOperation(native);
			if (operation == null || native.name != IrValueLaneRuntime.storageName(operation))
				throw 'Lane storage primitive ${native.name} is not found by its runtime symbol';
		}
		if (IrValueLaneRuntime.storageOperation({
			name: IrValueLaneRuntime.storageName(IrLaneStorageOperation.Length),
			library: "haxeon_runtime",
			symbol: "__lane_storage_lengths",
			arguments: [Array(Dyn)],
			result: I32
		}) != null)
			throw "A lane storage primitive was found by a symbol that only starts like one";
		function program(natives:Array<IrNative>):IrProgram {
			var made = new IrProgram("main"), main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			made.natives = natives;
			return made;
		}
		function primitive(operation:IrLaneStorageOperation, arguments:Array<IrType>, result:IrType):IrNative
			return {
				name: IrValueLaneRuntime.storageName(operation),
				library: "haxeon_runtime",
				symbol: IrValueLaneRuntime.storageSymbol(operation),
				arguments: arguments,
				result: result
			};
		IrVerifier.verify(program([primitive(IrLaneStorageOperation.ReadValidity, [Array(Dyn), I32], Bool)]));
		for (malformed in [
			primitive(IrLaneStorageOperation.Length, [Array(Dyn)], Bool),
			primitive(IrLaneStorageOperation.ReadValidity, [Array(Dyn)], Bool),
			primitive(IrLaneStorageOperation.CopyScalars, [Array(Dyn), I32, Array(Dyn), I32], Void)
		])
			rejected(program([malformed]),
				'Invalid lane storage primitive "${malformed.name}": its signature does not fit its operation');
	}

	/**
	 * The intrinsics (`IrIntrinsic`): each linkage name declares its intrinsic and no other name does, a call of each at its signature
	 * verifies, and a call that does not fit its intrinsic's signature is rejected.
	 */
	static function verifyIntrinsicDeclarations():Void {
		for (expected in [
			{name: IrReceiverCheck.NAME, intrinsic: IrIntrinsic.ReceiverCheck},
			{name: IrReferenceIdentity.NAME, intrinsic: IrIntrinsic.ReferenceIdentity},
			{name: IrScalarWordBits.PACK, intrinsic: IrIntrinsic.ScalarWordPack},
			{name: IrScalarWordBits.UNPACK, intrinsic: IrIntrinsic.ScalarWordUnpack},
			{name: IrValueLaneReference.PACK, intrinsic: IrIntrinsic.LaneReferencePack},
			{name: IrValueLaneReference.UNPACK, intrinsic: IrIntrinsic.LaneReferenceUnpack},
			{name: IrHlFrameStorage.RESULT_AREA, intrinsic: IrIntrinsic.ResultArea},
			{name: IrHlFrameStorage.AREA_STORE, intrinsic: IrIntrinsic.AreaStore},
			{name: IrHlFrameStorage.AREA_LOAD, intrinsic: IrIntrinsic.AreaLoad},
			{name: IrHlFrameStorage.FRAME_BYTES, intrinsic: IrIntrinsic.FrameBytes},
			{name: "$word:scalar-pack-wide", intrinsic: IrIntrinsic.NotIntrinsic},
			{name: "$lane:reference-other", intrinsic: IrIntrinsic.NotIntrinsic},
			{name: "$hl:result-areas", intrinsic: IrIntrinsic.NotIntrinsic}
		])
			if (IrSymbol.of(expected.name).intrinsic() != expected.intrinsic)
				throw 'The symbol ${expected.name} does not declare its intrinsic';
		var reference:IrType = Obj(SymbolTable.intern("Reference"));
		function program(build:IrBuilder->Void):IrProgram {
			var made = new IrProgram("main"), builder = new IrBuilder();
			made.objects.push({
				name: "Reference",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: []
			});
			build(builder);
			builder.returnValue(builder.constInt(0));
			made.functions.push(builder.finish("main", I32, Ordinary));
			return made;
		}
		IrVerifier.verify(program(builder -> {
			var value = builder.argument("value", reference), pointer = builder.argument("pointer", RawPtr);
			builder.call(IrReceiverCheck.NAME, [value], Void);
			builder.call(IrReferenceIdentity.NAME, [value, value], Bool);
			var word = builder.call(IrScalarWordBits.PACK, [pointer], I64);
			builder.call(IrScalarWordBits.UNPACK, [word], RawPtr);
			var carrier = builder.call(IrValueLaneReference.PACK, [value], IrValueLaneReference.type());
			builder.call(IrValueLaneReference.UNPACK, [carrier], reference);
			var size = builder.constInt(IrHlFrameStorage.SLOT_BYTES),
				area = builder.call(IrHlFrameStorage.RESULT_AREA, [size], IrHlFrameStorage.AREA),
				offset = builder.constInt(0);
			builder.call(IrHlFrameStorage.AREA_STORE, [area, offset, builder.constInt(42)], Void);
			builder.call(IrHlFrameStorage.AREA_LOAD, [area, offset], I32);
			builder.call(IrHlFrameStorage.FRAME_BYTES, [size], RawPtr);
		}));
		for (malformed in [{build: (builder: IrBuilder) -> {
			builder.call(IrScalarWordBits.PACK, [builder.constInt(1)], I32);
		},
			expected: "Invalid scalar word transport signature"},
			{build: (builder: IrBuilder) -> {
			builder.call(IrScalarWordBits.UNPACK, [builder.argument("word", I64)], I64);
		},
			expected: "Invalid scalar word transport signature"},
			{build: (builder: IrBuilder) -> {
			builder.call(IrValueLaneReference.PACK, [builder.constInt(1)], IrValueLaneReference.type());
		},
			expected: "Invalid lane reference cast"},
			{build: (builder: IrBuilder) -> {
			builder.call(IrReferenceIdentity.NAME, [builder.constInt(1), builder.constInt(2)], Bool);
		},
			expected: "Reference identity requires class or interface references"},
			{build: (builder: IrBuilder) -> {
			builder.call(IrReceiverCheck.NAME, [builder.constInt(1)], Void);
		},
			expected: "Invalid receiver check"},
			{build: (builder: IrBuilder) -> {
			builder.call(IrHlFrameStorage.AREA_LOAD, [builder.constInt(8), builder.constInt(0)], I32);
		},
			expected: "Invalid result area intrinsic type"},
			{build: (builder: IrBuilder) -> {
			builder.call(IrHlFrameStorage.FRAME_BYTES, [builder.constInt(8)], I32);
		},
			expected: "Invalid frame bytes intrinsic"}])
			rejected(program(malformed.build), malformed.expected);
	}

	/**
	 * The declared Dynamic boundary helpers (checked casts, value interface boxes, typed dispatch, generic owner erasure): a
	 * program of each operation verifies, and each malformed declaration is rejected.
	 */
	static function verifyDynamicHelperDeclarations():Void {
		var value:IrType = Obj(SymbolTable.intern("P")),
			box:IrType = Obj(SymbolTable.intern("Box")),
			contract:IrType = Virtual(SymbolTable.intern("I"));
		function helper(name:String, arguments:Array<IrType>, result:IrType, subject:IrType,
				operation:ProviderOperation):IrFunction {
			var builder = new IrBuilder();
			for (index in 0...arguments.length)
				builder.argument('argument$index', arguments[index]);
			builder.returnValue(switch result {
				case Void: builder.constVoid();
				case Bool: builder.constBool(false);
				case I32: builder.constInt(0);
				default: builder.constNull(result);
			});
			return builder.finish(name, result, Provider(subject, operation));
		}
		function program(helpers:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "P",
				isValue: true,
				base: null,
				interfaces: ["I"],
				methods: [],
				fields: []
			});
			made.objects.push({
				name: "Box",
				isValue: false,
				base: null,
				interfaces: ["I"],
				methods: [],
				fields: [{name: "$value", type: value}]
			});
			made.interfaces.push({name: "I", bases: [], methods: []});
			for (name in ["E", "F"])
				made.enums.push({name: name, cases: [{name: "A", params: []}]});
			var main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			for (extra in helpers)
				made.functions.push(extra);
			return made;
		}
		IrVerifier.verify(program([
			helper("cast", [Dyn], I32, I32, ProviderOperation.CheckedCast),
			// The closed enum tag ABI carries the enum as its tag and keeps the declaration.
			helper("enum-cast", [Dyn], EnumTag(SymbolTable.intern("E")), Enum(SymbolTable.intern("E")),
				ProviderOperation.CheckedCast),
			// The scalar closure ABI rewrites a closure's signature (e.g. a struct result area) and keeps the declaration.
			helper("closure-cast", [Dyn], Function([Abstract(SymbolTable.intern("$hl:result-area"))], I32),
				Function([], value),
				ProviderOperation.CheckedCast),
			helper("unbox", [Dyn], value, value, ProviderOperation.InterfaceUnbox),
			helper("interface-cast", [Dyn], contract, contract, ProviderOperation.InterfaceCast),
			helper("test", [Dyn], Bool, value,
				ProviderOperations.detailed(ProviderOperation.InterfaceTypeTest, "exact")),
			helper("box-method", [box, I32], I32, value,
				ProviderOperations.detailed(ProviderOperation.InterfaceBox, "m")),
			helper("generic-test", [Dyn], Bool, box,
				ProviderOperations.detailed(ProviderOperation.GenericTypeTest, "instance")),
			helper("erased", [Dyn, I32], Void, box,
				ProviderOperations.detailed(ProviderOperation.GenericErased, "set:x")),
			helper("entry", [Dyn], I32, box,
				ProviderOperations.detailed(ProviderOperation.TypedDispatchEntry, "entry")),
			helper("dispatch", [contract, I32], I32, contract,
				ProviderOperations.detailed(ProviderOperation.DynamicDispatch, "dispatch"))
		]));
		final misfit = "its signature does not fit its operation";
		for (malformed in [
			{helper: helper("cast", [Dyn], Bool, I32, ProviderOperation.CheckedCast), expected: misfit},
			{helper: helper("cast", [I32], I32, I32, ProviderOperation.CheckedCast), expected: misfit},
			{
				helper: helper("enum-cast", [Dyn], EnumTag(SymbolTable.intern("F")), Enum(SymbolTable.intern("E")),
					ProviderOperation.CheckedCast),
				expected: misfit
			},
			{
				helper: helper("closure-cast", [Dyn], I32, Function([], value), ProviderOperation.CheckedCast),
				expected: misfit
			},
			{helper: helper("unbox", [Dyn], value, contract, ProviderOperation.InterfaceUnbox), expected: misfit},
			{helper: helper("unbox", [Dyn, Dyn], value, value, ProviderOperation.InterfaceUnbox), expected: misfit},
			{
				helper: helper("interface-cast", [Dyn], value, contract, ProviderOperation.InterfaceCast),
				expected: misfit
			},
			{
				helper: helper("test", [Dyn], I32, value,
					ProviderOperations.detailed(ProviderOperation.InterfaceTypeTest, "exact")),
				expected: misfit
			},
			{
				helper: helper("box-method", [], I32, value,
					ProviderOperations.detailed(ProviderOperation.InterfaceBox, "m")),
				expected: misfit
			},
			{
				helper: helper("generic-test", [value], Bool, box,
					ProviderOperations.detailed(ProviderOperation.GenericTypeTest, "instance")),
				expected: misfit
			},
			{
				helper: helper("erased", [box, I32], Void, box,
					ProviderOperations.detailed(ProviderOperation.GenericErased, "set:x")),
				expected: misfit
			},
			{
				helper: helper("entry", [], I32, box,
					ProviderOperations.detailed(ProviderOperation.TypedDispatchEntry, "entry")),
				expected: misfit
			},
			{
				helper: helper("dispatch", [Dyn, I32], I32, contract,
					ProviderOperations.detailed(ProviderOperation.DynamicDispatch, "dispatch")),
				expected: misfit
			}
		])
			rejected(program([malformed.helper]), "Invalid Dynamic boundary helper \"" + malformed.helper.name + "\": "
				+ malformed.expected);
	}

	/**
	 * Copies in another ABI (`ScalarArguments`, `OptionalScalar`), which carry their original's declaration: a program of copies,
	 * also of copies and of originals it no longer holds, verifies, and a copy that names itself, declares other than its original
	 * is, or copies a typed dispatcher or entry but takes another receiver, is rejected.
	 */
	static function verifyCopyDeclarations():Void {
		var contract:IrType = Virtual(SymbolTable.intern("I")), dispatch = "$typed-dispatch:1:I:m";
		var dispatcher:IrFunctionKind = Provider(contract,
			ProviderOperations.detailed(ProviderOperation.DynamicDispatch, dispatch)),
			entry:IrFunctionKind = Provider(Obj(SymbolTable.intern("Box")),
				ProviderOperations.detailed(ProviderOperation.TypedDispatchEntry,
				dispatch));
		function made(name:String, arguments:Array<IrType>, kind:IrFunctionKind):IrFunction {
			var builder = new IrBuilder();
			for (index in 0...arguments.length)
				builder.argument('argument$index', arguments[index]);
			builder.returnValue(builder.constInt(0));
			return builder.finish(name, I32, kind);
		}
		function program(functions:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "Box",
				isValue: false,
				base: null,
				interfaces: ["I"],
				methods: [],
				fields: []
			});
			made.interfaces.push({name: "I", bases: [], methods: []});
			var main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			for (fn in functions)
				made.functions.push(fn);
			return made;
		}
		var optionalEntry:IrFunctionKind = OptionalScalar("entry", entry);
		IrVerifier.verify(program([
			made("f", [I32], Ordinary),
			made("$scalar-arguments:f", [I32, I32], ScalarArguments("f", Ordinary)),
			made("dispatch", [contract, I32], dispatcher),
			made("$scalar-arguments:dispatch", [contract, I32, I32], ScalarArguments("dispatch", dispatcher)),
			made("entry", [Dyn, I32], entry),
			made("$optional-scalar:entry", [Dyn, I32], optionalEntry),
			made("$scalar-arguments:$optional-scalar:entry", [Dyn, I32, I32],
				ScalarArguments("$optional-scalar:entry", optionalEntry)),
			// The original may be gone: a copy stands for it by its declaration alone.
			made("$scalar-arguments:gone", [Dyn], ScalarArguments("gone", entry))
		]));
		final receiver = "a copy of a typed dispatcher or entry takes its receiver as";
		for (malformed in [
			{
				functions: [made("$scalar-arguments:f", [I32], ScalarArguments("$scalar-arguments:f", Ordinary))],
				expected: "it names itself as its original"
			},
			{
				functions: [
					made("f", [I32], Ordinary),
					made("$scalar-arguments:f", [I32], ScalarArguments("f", SourceLambda))
				],
				expected: 'it declares its original "f" lambda, which is ordinary'
			},
			{
				functions: [
					made("entry", [Dyn, I32], entry),
					made("$optional-scalar:entry", [Dyn, I32], OptionalScalar("entry", dispatcher))
				],
				expected: 'it declares its original "entry"'
			},
			{functions: [made("$scalar-arguments:gone", [I32], ScalarArguments("gone", entry))], expected: receiver},
			{functions: [made("$scalar-arguments:gone", [], ScalarArguments("gone", entry))], expected: receiver},
			{
				functions: [made("$scalar-arguments:gone", [Dyn, I32], ScalarArguments("gone", dispatcher))],
				expected: receiver
			},
			{
				functions: [
					made("$scalar-arguments:gone", [I32], ScalarArguments("gone", OptionalScalar("source", dispatcher)))
				],
				expected: receiver
			}
		])
			rejected(program(malformed.functions),
				"Invalid ABI copy \"" + malformed.functions[malformed.functions.length - 1].name
				+ "\": " + malformed.expected);
	}

	/**
	 * The declared enum helpers: the enum Dynamic family (box, view, unbox, type test, equality dispatcher) and an inline enum's
	 * case helpers. A program of each verifies, also as the closed enum tag ABI and the inline storage rewrite them, and each
	 * malformed declaration is rejected.
	 */
	static function verifyEnumHelperDeclarations():Void {
		var record:IrType = Obj(SymbolTable.intern("$inline-enum:L"));
		function helper(name:String, arguments:Array<IrType>, result:IrType, kind:IrFunctionKind):IrFunction {
			var builder = new IrBuilder();
			for (index in 0...arguments.length)
				builder.argument('argument$index', arguments[index]);
			builder.returnValue(switch result {
				case Void: builder.constVoid();
				case Bool: builder.constBool(false);
				case I32: builder.constInt(0);
				case Obj(nameSym) if (nameSym.name() == "$inline-enum:L"): var name = nameSym.name();
					var made = builder.valueInit(name);
					builder.fieldSet(made, "tag", builder.constInt(0));
					builder.fieldSet(made, "scalar0", builder.constInt(0));
					made;
				default: builder.constNull(result);
			});
			return builder.finish(name, result, kind);
		}
		function program(helpers:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "$inline-enum:L",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "tag", type: I32}, {name: "scalar0", type: I32}],
				inlineEnum: "L"
			});
			made.enums.push({name: "E", cases: [{name: "A", params: []}]});
			made.enums.push({
				name: "L",
				inlineStorage: "$inline-enum:L",
				cases: [{name: "None", params: []}, {name: "Some", params: [I32]}]
			});
			var main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			for (extra in helpers)
				made.functions.push(extra);
			return made;
		}
		var dynamicArray:IrType = Array(Dyn);
		IrVerifier.verify(program([
			helper("box", [Enum(SymbolTable.intern("E"))], Dyn, EnumDynamicBox(Enum(SymbolTable.intern("E")), false)),
			// The closed enum tag ABI carries the enum as its tag and keeps the declaration.
			helper("tag-box", [EnumTag(SymbolTable.intern("E"))], Dyn,
				EnumDynamicBox(Enum(SymbolTable.intern("E")), false)),
			helper("view", [dynamicArray], dynamicArray, EnumDynamicBox(Enum(SymbolTable.intern("E")), true)),
			helper("unbox", [Dyn], Enum(SymbolTable.intern("E")), EnumDynamicUnbox(Enum(SymbolTable.intern("E")))),
			helper("test", [Dyn], Bool, EnumDynamicTest(Enum(SymbolTable.intern("E")), false)),
			helper("exact-test", [Dyn], Bool, EnumDynamicTest(Enum(SymbolTable.intern("E")), true)),
			helper("equal", [Dyn, Dyn], Bool, EnumDynamicEquality(false)),
			helper("reflect", [Dyn, Dyn], Bool, EnumDynamicEquality(true)),
			helper("construct-none", [], record, InlineEnumCase(Enum(SymbolTable.intern("L")), Construct(0))),
			helper("construct-some", [I32], record, InlineEnumCase(Enum(SymbolTable.intern("L")), Construct(1))),
			helper("field", [record], I32, InlineEnumCase(Enum(SymbolTable.intern("L")), Field(1, 0))),
			helper("null", [], record, InlineEnumCase(Enum(SymbolTable.intern("L")), NullValue)),
			helper("index", [record], I32, InlineEnumCase(Enum(SymbolTable.intern("L")), Index)),
			helper("is-null", [record], Bool, InlineEnumCase(Enum(SymbolTable.intern("L")), IsNull))
		]));
		final misfit = "its signature does not fit its declaration";
		for (malformed in [
			{helper: helper("box", [I32], Dyn, EnumDynamicBox(Enum(SymbolTable.intern("E")), false)), expected: misfit},
			{
				helper: helper("box", [Enum(SymbolTable.intern("E"))], Bool,
					EnumDynamicBox(Enum(SymbolTable.intern("E")), false)),
				expected: misfit
			},
			{
				helper: helper("tag-box", [EnumTag(SymbolTable.intern("F"))], Dyn,
					EnumDynamicBox(Enum(SymbolTable.intern("E")), false)),
				expected: misfit
			},
			{
				helper: helper("view", [Enum(SymbolTable.intern("E"))], dynamicArray,
					EnumDynamicBox(Enum(SymbolTable.intern("E")), true)),
				expected: misfit
			},
			{helper: helper("unbox", [Dyn], I32, EnumDynamicUnbox(Enum(SymbolTable.intern("E")))), expected: misfit},
			{
				helper: helper("test", [Dyn], I32, EnumDynamicTest(Enum(SymbolTable.intern("E")), false)),
				expected: misfit
			},
			{
				helper: helper("test", [Dyn, Dyn], Bool, EnumDynamicTest(Enum(SymbolTable.intern("E")), true)),
				expected: misfit
			},
			{helper: helper("equal", [Dyn], Bool, EnumDynamicEquality(false)), expected: misfit},
			{
				helper: helper("box", [Dyn], Dyn, EnumDynamicBox(I32, false)),
				expected: "it is not declared for an enum of the program"
			},
			{
				helper: helper("test", [Dyn], Bool, EnumDynamicTest(Enum(SymbolTable.intern("F")), false)),
				expected: "it is not declared for an enum of the program"
			},
			{
				helper: helper("construct", [record], record, InlineEnumCase(Enum(SymbolTable.intern("E")), NullValue)),
				expected: "its enum has no inline storage"
			},
			{
				helper: helper("construct", [], record, InlineEnumCase(Enum(SymbolTable.intern("L")), Construct(1))),
				expected: misfit
			},
			{
				helper: helper("construct", [], record, InlineEnumCase(Enum(SymbolTable.intern("L")), Construct(2))),
				expected: misfit
			},
			{
				helper: helper("field", [record], I32, InlineEnumCase(Enum(SymbolTable.intern("L")), Field(0, 0))),
				expected: misfit
			},
			{
				helper: helper("field", [I32], I32, InlineEnumCase(Enum(SymbolTable.intern("L")), Field(1, 0))),
				expected: misfit
			},
			{
				helper: helper("null", [record], record, InlineEnumCase(Enum(SymbolTable.intern("L")), NullValue)),
				expected: misfit
			},
			{
				helper: helper("index", [record], Bool, InlineEnumCase(Enum(SymbolTable.intern("L")), Index)),
				expected: misfit
			},
			{
				helper: helper("is-null", [], Bool, InlineEnumCase(Enum(SymbolTable.intern("L")), IsNull)),
				expected: misfit
			}
		])
			rejected(program([malformed.helper]), "Invalid enum helper \"" + malformed.helper.name + "\": "
				+ malformed.expected);
	}

	/**
	 * The declared optional and nullable helpers: an optional value's copy, box and unbox, an optional field's readers, writers and
	 * place method, and a nullable scalar's require, equality, make, payload and normalizer. A program of each verifies, and each
	 * malformed declaration is rejected.
	 */
	static function verifyOptionalHelperDeclarations():Void {
		var value:IrType = Obj(SymbolTable.intern("V")),
			optional:IrType = Nullable(Obj(SymbolTable.intern("V"))),
			inner:IrType = Obj(SymbolTable.intern("W")),
			optionalInner:IrType = Nullable(Obj(SymbolTable.intern("W"))),
			owner:IrType = Obj(SymbolTable.intern("O")),
			wrapper:IrType = Obj(SymbolTable.intern(IrOptionalScalarFlow.wrapperName("V")));
		function helper(name:String, arguments:Array<IrType>, result:IrType, kind:IrFunctionKind):IrFunction {
			var builder = new IrBuilder();
			for (index in 0...arguments.length)
				builder.argument('argument$index', arguments[index]);
			builder.returnValue(switch result {
				case Void: builder.constVoid();
				case Bool: builder.constBool(false);
				case I32: builder.constInt(0);
				case Obj(sym) if (sym.name() == "V"):
					var made = builder.valueInit("V");
					builder.fieldSet(made, "x", builder.constInt(0));
					builder.fieldSet(made, "inner", builder.constNull(optionalInner));
					builder.fieldSet(made, "pair", builder.valueInit("W"));
					made;
				case Obj(sym) if (sym.name() == "W"):
					var made = builder.valueInit("W");
					builder.fieldSet(made, "y", builder.constInt(0));
					made;
				default: builder.constNull(result);
			});
			return builder.finish(name, result, kind);
		}
		function program(helpers:Array<IrFunction>):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "O",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				// The optional field `f` as the storage stage leaves its owner: its slots, a flag for it and for `inner`.
				fields: [
					{name: IrInlineValueLayout.slotName("f", [], true), type: Bool},
					{name: IrInlineValueLayout.slotName("f", ["x"], false), type: I32},
					{name: IrInlineValueLayout.slotName("f", ["inner"], true), type: Bool},
					{name: IrInlineValueLayout.slotName("f", ["inner", "y"], false), type: I32},
					{name: IrInlineValueLayout.slotName("f", ["pair", "y"], false), type: I32},
					{name: "n", type: I32}
				]
			});
			made.objects.push({
				name: "V",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "x", type: I32}, {name: "inner", type: optionalInner}, {name: "pair", type: inner}]
			});
			made.objects.push({
				name: "W",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "y", type: I32}]
			});
			made.objects.push({
				name: IrOptionalScalarFlow.wrapperName("V"),
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: []
			});
			var main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			for (extra in helpers)
				made.functions.push(extra);
			return made;
		}
		function field(path:Array<String>, role:IrOptionalFieldRole):IrFunctionKind
			return OptionalField(owner, "f", path, role);
		IrVerifier.verify(program([
			helper("copy", [optional], optional, Provider(value, ProviderOperation.OptionalCopy)),
			helper("box", [wrapper], optional, Provider(value, ProviderOperation.OptionalBox)),
			helper("unbox", [optional], wrapper, Provider(value, ProviderOperation.OptionalUnbox)),
			helper("read", [owner], optional, field([], IrOptionalFieldRole.FieldRead)),
			helper("write", [owner, optional], Void, field([], IrOptionalFieldRole.FieldWrite)),
			helper("place-read", [owner], value, field([], IrOptionalFieldRole.PlaceRead(true))),
			helper("inner-read", [owner], optionalInner, field(["inner"], IrOptionalFieldRole.PlaceRead(false))),
			helper("inner-unwrapped", [owner], inner, field(["inner"], IrOptionalFieldRole.PlaceRead(true))),
			helper("inner-write", [owner, optionalInner], Void, field(["inner"], IrOptionalFieldRole.PlaceWrite)),
			helper("pair-read", [owner], inner, field(["pair"], IrOptionalFieldRole.PlaceRead(false))),
			helper("method", [owner, I32], I32, field([], IrOptionalFieldRole.PlaceMethod("V.method"))),
			helper("require", [Bool, I32], I32, NullableScalar(I32, IrNullableScalarRole.Require)),
			helper("equal", [Bool, I32, Bool, I32], Bool, NullableScalar(I32, IrNullableScalarRole.Equal)),
			helper("make", [Bool, I32], Nullable(I32), NullableScalar(I32, IrNullableScalarRole.Make)),
			helper("payload", [Nullable(I32)], I32, NullableScalar(I32, IrNullableScalarRole.Payload)),
			helper("normalize", [Nullable(I32)], Nullable(I32),
				NullableScalar(I32, IrNullableScalarRole.Normalize(1, true))),
			helper("normalize-wide", [Nullable(I64)], Nullable(I64),
				NullableScalar(I64, IrNullableScalarRole.Normalize(4, false)))
		]));
		final misfit = "its signature does not fit its declaration";
		for (malformed in [
			{
				helper: helper("copy", [optional], Bool, Provider(value, ProviderOperation.OptionalCopy)),
				expected: misfit
			},
			{
				helper: helper("box", [optional], optional, Provider(value, ProviderOperation.OptionalBox)),
				expected: misfit
			},
			{
				helper: helper("unbox", [optional], optional, Provider(value, ProviderOperation.OptionalUnbox)),
				expected: misfit
			},
			{
				helper: helper("box", [wrapper], optional, Provider(owner, ProviderOperation.OptionalBox)),
				expected: "it is not declared for a value class"
			},
			{
				helper: helper("read", [owner], optional,
					OptionalField(Obj(SymbolTable.intern("Z")), "f", [], IrOptionalFieldRole.FieldRead)),
				expected: "it is not declared for a class of the program"
			},
			{
				helper: helper("read", [owner], optional,
					OptionalField(owner, "missing", [], IrOptionalFieldRole.FieldRead)),
				expected: 'O stores no optional field "missing"'
			},
			{
				helper: helper("read", [owner], I32, OptionalField(owner, "n", [], IrOptionalFieldRole.FieldRead)),
				expected: 'O stores no optional field "n"'
			},
			{
				helper: helper("x-read", [owner], I32, field(["x"], IrOptionalFieldRole.PlaceRead(false))),
				expected: misfit
			},
			{
				helper: helper("inner-read", [owner], inner, field(["inner"], IrOptionalFieldRole.PlaceRead(false))),
				expected: misfit
			},
			{
				helper: helper("pair-read", [owner], Nullable(inner),
					field(["pair"], IrOptionalFieldRole.PlaceRead(false))),
				expected: misfit
			},
			{
				helper: helper("read", [owner], optionalInner, field(["inner"], IrOptionalFieldRole.FieldRead)),
				expected: misfit
			},
			{helper: helper("read", [owner], value, field([], IrOptionalFieldRole.FieldRead)), expected: misfit},
			{helper: helper("write", [owner, value], Void, field([], IrOptionalFieldRole.FieldWrite)),
				expected: misfit},
			{
				helper: helper("write", [owner, optional], I32, field([], IrOptionalFieldRole.FieldWrite)),
				expected: misfit
			},
			{
				helper: helper("place-read", [owner], optional, field([], IrOptionalFieldRole.PlaceRead(false))),
				expected: misfit
			},
			{
				helper: helper("place-read", [owner], optional, field([], IrOptionalFieldRole.PlaceRead(true))),
				expected: misfit
			},
			{
				helper: helper("pair-read", [owner], inner, field(["pair"], IrOptionalFieldRole.PlaceRead(true))),
				expected: misfit
			},
			{
				helper: helper("place-write", [owner, value], Void, field([], IrOptionalFieldRole.PlaceWrite)),
				expected: misfit
			},
			{
				helper: helper("inner-write", [owner, inner], Void, field(["inner"], IrOptionalFieldRole.PlaceWrite)),
				expected: misfit
			},
			{
				helper: helper("method", [I32], I32, field([], IrOptionalFieldRole.PlaceMethod("V.method"))),
				expected: misfit
			},
			{
				helper: helper("require", [Bool, value], value, NullableScalar(value, IrNullableScalarRole.Require)),
				expected: "it is not declared for a scalar"
			},
			{
				helper: helper("require", [Bool, I32], Bool, NullableScalar(I32, IrNullableScalarRole.Require)),
				expected: misfit
			},
			{
				helper: helper("equal", [Bool, I32], Bool, NullableScalar(I32, IrNullableScalarRole.Equal)),
				expected: misfit
			},
			{helper: helper("make", [Bool, I32], I32, NullableScalar(I32, IrNullableScalarRole.Make)),
				expected: misfit},
			{helper: helper("payload", [I32], I32, NullableScalar(I32, IrNullableScalarRole.Payload)),
				expected: misfit},
			{
				helper: helper("normalize", [Nullable(I32)], Nullable(I32),
					NullableScalar(I32, IrNullableScalarRole.Normalize(4, true))),
				expected: misfit
			},
			{
				helper: helper("normalize", [Nullable(F64)], Nullable(F64),
					NullableScalar(F64, IrNullableScalarRole.Normalize(4, true))),
				expected: "a normalizer serves an integer"
			}
		])
			rejected(program([malformed.helper]), "Invalid optional helper \"" + malformed.helper.name + "\": "
				+ malformed.expected);
	}

	/**
	 * The generated object roles a pass declares instead of a name: an optional value's components wrapper and a split nullable
	 * result's pair. A program of each verifies, and each malformed or doubled role is rejected.
	 */
	static function verifyObjectRoles():Void {
		function program(objects:Array<IrObject>):IrProgram {
			var made = new IrProgram("main");
			made.objects.push({
				name: "V",
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "x", type: I32}]
			});
			made.objects.push({
				name: "C",
				isValue: false,
				base: null,
				interfaces: [],
				methods: [],
				fields: []
			});
			for (object in objects)
				made.objects.push(object);
			var main = new IrBuilder();
			main.returnValue(main.constInt(0));
			made.functions.push(main.finish("main", I32, Ordinary));
			return made;
		}
		function components(name:String, isValue:Bool, value:String):IrObject
			return {
				name: name,
				isValue: isValue,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "$slot0", type: Bool}, {name: "$slot1", type: I32}],
				optionalComponents: value
			};
		function pair(name:String, fields:Array<IrObjectField>, scalar:IrType, ?inlineEnum:String):IrObject
			return {
				name: name,
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: fields,
				nullableResult: scalar,
				inlineEnum: inlineEnum
			};
		final present:IrObjectField = {name: "present", type: Bool};
		IrVerifier.verify(program([
			components("components:V", true, "V"),
			pair("pair:I32", [present, {name: "payload", type: I32}], I32),
			pair("pair:F64", [present, {name: "payload", type: F64}], F64)
		]));
		for (malformed in [
			{
				object: components("components:V", false, "V"),
				expected: "must be a value object other than its value"
			},
			{object: components("V2", true, "V2"), expected: "must be a value object other than its value"},
			{object: components("components:C", true, "C"), expected: "hold non-value \"C\""},
			{
				object: pair("pair:I32", [present, {name: "payload", type: I64}], I32),
				expected: "is not a value of its flag and payload"
			},
			{
				object: pair("pair:I32", [{name: "payload", type: I32}], I32),
				expected: "is not a value of its flag and payload"
			},
			{
				object: pair("pair:String", [present, {name: "payload", type: Obj(SymbolTable.intern("String"))}],
					Obj(SymbolTable.intern("String"))),
				expected: "is not a value of its flag and payload"
			},
			{
				object: pair("pair:I32", [present, {name: "payload", type: I32}], I32, "L"),
				expected: "declares more than one generated role"
			}
		])
			rejected(program([malformed.object]), malformed.expected);
	}

	static function rejected(program:IrProgram, expected:String):Void {
		try {
			IrVerifier.verify(program);
		} catch (error:InternalError) {
			if (error.message.indexOf(expected) >= 0)
				return;
			throw error;
		}
		throw 'Verifier accepted malformed IR: $expected';
	}

	static function typeError(source:String):Void {
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.code == "E1002" || error.diagnostic.code == "E1009")
				return;
			throw error;
		}
		throw "Expected a typed conversion diagnostic";
	}

	static function rejectedFunctions(program:IrProgram, names:Map<String, Bool>, expected:String):Void {
		try {
			IrVerifier.verifyFunctions(program, names);
		} catch (error:InternalError) {
			if (error.message.indexOf(expected) >= 0)
				return;
			throw error;
		}
		throw 'Selective verifier accepted malformed IR: $expected';
	}

	static function verifyValueConstructionShape():Void {
		var value:IrObject = {
			name: "ShapeValue",
			isValue: true,
			base: null,
			interfaces: [],
			fields: [],
			methods: []
		};
		var reference:IrObject = {
			name: "ShapeReference",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [],
			methods: []
		};
		var oldAllocation = new IrBuilder();
		oldAllocation.newObject(value.name);
		oldAllocation.returnValue(oldAllocation.constInt(42));
		var oldProgram = new IrProgram("main");
		oldProgram.objects = [value, reference];
		oldProgram.functions = [
			oldAllocation.finish("main", I32, Ordinary)
		];
		rejected(oldProgram, 'IR object allocation cannot initialize value "ShapeValue"');

		var invalidValue = new IrBuilder();
		invalidValue.valueInit(reference.name);
		invalidValue.returnValue(invalidValue.constInt(42));
		oldProgram.functions = [
			invalidValue.finish("main", I32, Ordinary)
		];
		rejected(oldProgram, 'Unknown or mismatched IR value "ShapeReference"');

		var valid = new IrBuilder();
		valid.valueInit(value.name);
		valid.returnValue(valid.constInt(42));
		var legacy = new IrBuilder();
		legacy.argument("this", Obj(SymbolTable.intern(value.name)));
		legacy.returnValue(legacy.constVoid());
		oldProgram.functions = [
			valid.finish("main", I32, Ordinary),
			legacy.finish("ShapeValue.new", Void, Ordinary)
		];
		rejected(oldProgram, 'IR value constructor "ShapeValue.new" must return its value');
		var receiverConstructor = new IrBuilder(),
			receiver = receiverConstructor.argument("this", Obj(SymbolTable.intern(value.name)));
		receiverConstructor.returnValue(receiver);
		oldProgram.functions[1] = receiverConstructor.finish("ShapeValue.new", Obj(SymbolTable.intern(value.name)),
			Ordinary);
		rejected(oldProgram, 'IR value constructor "ShapeValue.new" must not take a receiver');
		oldProgram.functions.pop();
		IrVerifier.verify(oldProgram);
		var decoded = compiler.ir.codec.CanonicalIrCodec.decode(compiler.ir.codec.CanonicalIrCodec.encode(oldProgram));
		IrVerifier.verify(decoded);
	}

	/**
	 * A dropped value's debug binding keeps its id: new values are numbered above it, so no other value takes it (a body has one
	 * value table, so a binding cannot name another value of the same id).
	 */
	static function verifyStaleDebugBindings():Void {
		var builder = new IrBuilder(),
			input = builder.argument("input", I32),
			dropped = new IrValue(40, "dropped", Obj(SymbolTable.intern("Gone")));
		builder.returnValue(input);
		function binding(value:IrValue):compiler.ir.IrFunction.IrDebugBinding
			return {
				identity: "local:dropped",
				name: "dropped",
				value: value,
				anchor: compiler.core.SourceAnchor.file("test.hx"),
				scopeStart: 0,
				scopeEnd: 1
			};
		var fn = builder.finish("main", I32, Ordinary, [binding(dropped)]);
		var fresh = fn.body.thaw().newValue("fresh", compiler.ir.IrTypeIds.id(I32));
		if ((fresh:Int) != 41)
			throw 'A new value must be numbered above a bound one, not $fresh';
		var program = new IrProgram("main");
		program.functions.push(fn);
		IrVerifier.verify(program);
	}

	static function main():Void {
		verifyStaleDebugBindings();
		verifyValueConstructionShape();
		verifyLaneArrayInvariant();
		verifyScalarClosureDeclarations();
		verifyValueArrayDeclarations();
		verifyValueLaneRuntimeDeclarations();
		verifyLaneRuntimeDeclarations();
		verifyIntrinsicDeclarations();
		verifyDynamicHelperDeclarations();
		verifyCopyDeclarations();
		verifyEnumHelperDeclarations();
		verifyObjectRoles();
		verifyOptionalHelperDeclarations();
		var boxBuilder = new IrBuilder(),
			invalidInput = boxBuilder.argument("value", I32);
		boxBuilder.returnValue(boxBuilder.call(IrEnumDynamicDispatch.boxName(Enum(SymbolTable.intern("Example"))),
			[invalidInput], Dyn));
		var boxMain = boxBuilder.finish("main", Dyn, Ordinary);
		var dispatchRejected = false;
		try
			IrEnumDynamicDispatch.rewrite([boxMain])
		catch (error:InternalError) {
			if (error.message.indexOf("Invalid enum Dynamic box signature") < 0)
				throw error;
			dispatchRejected = true;
		}
		if (!dispatchRejected)
			throw "Enum Dynamic dispatch accepted an invalid typed box";
		var validBox = new IrBuilder(),
			enumInput = validBox.argument("value", Enum(SymbolTable.intern("Example")));
		validBox.returnValue(validBox.call(IrEnumDynamicDispatch.boxName(Enum(SymbolTable.intern("Example"))),
			[enumInput], Dyn));
		var reserved = new IrBuilder();
		reserved.returnValue(reserved.constVoid());
		var collisionRejected = false;
		try
			IrEnumDynamicDispatch.rewrite([
				validBox.finish("main", Dyn, Ordinary),
				reserved.finish(IrEnumDynamicDispatch.boxName(Enum(SymbolTable.intern("Example"))), Void, Ordinary)
			])
		catch (error:InternalError) {
			if (error.message.indexOf("has the name of the enum Dynamic helper") < 0)
				throw error;
			collisionRejected = true;
		}
		if (!collisionRejected)
			throw "Enum Dynamic dispatch renamed around a function with its helper's name";
		var invalidAdapter = new IrProgram("main");
		invalidAdapter.functions.push(boxMain.copyAs("main",
			EnumTagAdapter(EnumTag(SymbolTable.intern("Example")), true), Dyn));
		rejected(invalidAdapter, "Invalid enum tag adapter signature");
		var areaBuilder = new IrBuilder(),
			area = areaBuilder.call(IrHlFrameStorage.RESULT_AREA, [areaBuilder.constInt(IrHlFrameStorage.SLOT_BYTES)],
				IrHlFrameStorage.AREA);
		areaBuilder.returnValue(area);
		var areaProgram = new IrProgram("main");
		areaProgram.functions.push(areaBuilder.finish("main", area.type, Ordinary));
		rejected(areaProgram, "result area cannot be returned");

		var builder = new IrBuilder(),
			condition = builder.argument("condition", Bool),
			yes = builder.createBlock(),
			no = builder.createBlock();
		builder.branch(condition, yes, no);
		builder.select(no);
		var value = builder.constInt(42);
		builder.returnValue(value);
		builder.select(yes);
		builder.returnValue(value);
		var program = new IrProgram("main");
		program.functions.push(builder.finish("main", I32, Ordinary));
		rejected(program, "does not dominate");

		var phiBuilder = new IrBuilder(),
			flag = phiBuilder.argument("flag", Bool),
			left = phiBuilder.createBlock(),
			right = phiBuilder.createBlock(),
			join = phiBuilder.createBlock();
		phiBuilder.branch(flag, left, right);
		phiBuilder.select(left);
		var leftValue = phiBuilder.constInt(42);
		phiBuilder.jump(join);
		phiBuilder.select(right);
		phiBuilder.jump(join);
		phiBuilder.select(join);
		var merged = phiBuilder.phi(I32, [{block: left.id, value: leftValue}, {block: right.id, value: leftValue}]);
		phiBuilder.returnValue(merged);
		var phiProgram = new IrProgram("main");
		phiProgram.functions.push(phiBuilder.finish("main", I32, Ordinary));
		rejected(phiProgram, "does not dominate");

		var critical = new IrBuilder(),
			criticalFlag = critical.argument("flag", Bool),
			initial = critical.constInt(1),
			other = critical.createBlock(),
			criticalJoin = critical.createBlock();
		critical.branch(criticalFlag, criticalJoin, other);
		critical.select(other);
		var alternative = critical.constInt(42);
		critical.jump(criticalJoin);
		critical.select(criticalJoin);
		critical.returnValue(critical.phi(I32, [{block: 0, value: initial}, {block: other.id, value: alternative}]));
		var criticalProgram = new IrProgram("main"),
			criticalFunction = critical.finish("main", I32, Ordinary);
		criticalProgram.functions.push(criticalFunction);
		var before = compiler.ir.codec.IrBodyCodec.encode(criticalFunction);
		compiler.backend.hl.lower.HlLower.lower(criticalProgram);
		if (before.compare(compiler.ir.codec.IrBodyCodec.encode(criticalFunction)) != 0)
			throw "Phi edge splitting mutated cached SSA";
		IrVerifier.verify(criticalProgram);

		var cached = new IrBuilder(), cachedValue = cached.constInt(1);
		cached.returnValue(cachedValue);
		var invalid = new IrBuilder(), invalidValue = invalid.constInt(2);
		invalid.returnValue(invalidValue);
		var selectiveProgram = new IrProgram("cached");
		selectiveProgram.functions.push(cached.finish("cached", I32, Ordinary));
		selectiveProgram.functions.push(invalid.finish("edited", Bool, Ordinary));
		IrVerifier.verifyFunctions(selectiveProgram, ["cached" => true]);
		rejectedFunctions(selectiveProgram, ["edited" => true], "Wrong return type");

		typeError('function f(value:Dynamic):Int return 42; function main():Int { var g:(Int)->Int = f; return g("wrong"); }');
		typeError('function main():Int { var a:Array<Int> = [42]; var b:Array<Dynamic> = a; return 42; }');
		typeError('function main():Int { var a:Array<Int> = [42]; var b:Array<Null<Int>> = a; return 42; }');
		Sys.println("PASS: SSA dominance, edge uses, canonical types, and typed conversion diagnostics");
	}
}
