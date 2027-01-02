package compiler.backend.wasm.gc;

import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrFunction.IrValueLaneRole;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.values.IrValueLaneRuntime;
import compiler.backend.wasm.WasmArraySemantics;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmRuntimeSupport;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import runtime.ValueText;

/**
 * Exact array storage with `Array<Dynamic>` views for Wasm GC, ported from `native/runtime/arrays.c`.
 *
 * Every array shares one wrapper struct whose data field holds element-typed storage and whose
 * element-type field records the storage element type. Dynamic operations dispatch on that field
 * and reuse the concrete lowering for the selected storage, boxing on read and checking or
 * unboxing on write. Dynamic storage takes its element type on the first concrete view
 * (`__array_check_cast`): every element is validated before new storage replaces the old one.
 */
class WasmGcDynamicArrays {
	public static final OPERATIONS = WasmArraySemantics.DYNAMIC_OPERATIONS;

	final plan:WasmGcTypePlan;
	final module:WasmModule;
	final program:IrProgram;
	final functions:Map<String, Int>;
	final representation:WasmGcRepresentation;
	/** The module's representation, from which each helper takes its own function's (`forFunction`). */
	final sharedRepresentation:WasmGcRepresentation;
	final elements:Array<IrType>;
	final throws:Bool;
	final locals:Array<WasmLocal> = [];
	final body:Array<WasmInstruction> = [];
	var nextLocal:Int;

	public static function isOperation(name:String):Bool
		return WasmArraySemantics.isDynamicOperation(name);

	static inline final ACCEPTS_REF = "__haxeon_array_accepts_ref";
	static inline final ENCODE_REF = "__haxeon_array_encode_ref";
	static inline final RETYPE_REF = "__haxeon_array_retype_ref";

	/** Emit a module function for each dynamic-view native the program uses. */
	public static function register(module:WasmModule, functions:Map<String, Int>, plan:WasmGcTypePlan,
			representation:WasmGcRepresentation,
			program:IrProgram, used:Map<String, Bool>):Void {
		var operations = [
			for (native in program.natives)
				if (used.exists(native.name) && isOperation(native.name) && !functions.exists(native.name)) native
		];
		if (operations.length == 0)
			return;
		function shared(name:String, arguments:Array<IrType>, build:(WasmGcDynamicArrays) -> Int,
				result:IrType = Bytes):Void
			addShared(module, plan, program, representation, functions, name, arguments, build, result);
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)
			&& operations.any(native -> WasmArraySemantics.isDynamicValueReadOperation(native.name)))
			shared("$value-array:runtime:get", [Array(Dyn), I32], helper -> {
				var result = helper.allocateLocal(plan.valueType(Dyn));
				helper.get(0, 1, result);
				result;
			}, Dyn);
		// Arrays held in storage of arrays of one element type take that type (ADR 0034): each such element type gets
		// functions that test and give it, which retype its arrays, so those are made even without a concrete view.
		var elements = ordinaryElements(plan);
		elements.sort((left, right) -> WasmArraySemantics.arrayNestingDepth(left)
			- WasmArraySemantics.arrayNestingDepth(right));
		var adopted:Map<Int, Bool> = [];
		for (nested in WasmArraySemantics.nestedArrayTypes(elements, true))
			adopted.set(plan.runtimeTypeIds.id(nested.element), true);
		var checksCasts = operations.any(native -> native.name == "__array_check_cast"),
			writesValues = operations.any(native -> native.name == "__array_set_any"
				|| native.name == "__array_push_any"
				|| native.name == "__array_unshift_any" || native.name == "__array_insert_any"),
			hasSharedRef = elements.any(plan.usesSharedAnyStorage),
			hasAdoptedRef = elements.any(element -> adopted.exists(plan.runtimeTypeIds.id(element))
				&& plan.usesSharedAnyStorage(element)),
			needsAcceptsRef = hasSharedRef && (checksCasts || writesValues || hasAdoptedRef),
			needsRetypeRef = hasSharedRef && (checksCasts || hasAdoptedRef);
		// Reserve shared reference helpers before nested-array adoption helpers because nested arrays of reference
		// arrays can call them recursively.
		var acceptsRefIndex = needsAcceptsRef ? reserveShared(module, plan, functions, ACCEPTS_REF, [Dyn, TypeRef],
			Bool) : -1;
		var retypeRefIndex = needsRetypeRef ? reserveShared(module, plan, functions, RETYPE_REF, [Array(Dyn), TypeRef],
			Array(Dyn)) : -1;
		// Only non-anyref storage (primitives and ManagedBytes) needs per-element retype functions; all reference
		// element types share `anyref` storage and validate/retype in place via `__haxeon_array_retype_ref`.
		for (element in elements) {
			var id = plan.runtimeTypeIds.id(element);
			if (id == plan.runtimeTypeIds.id(Dyn) || (!checksCasts && !adopted.exists(id)))
				continue;
			if (!plan.usesSharedAnyStorage(element))
				shared(retypeName(element, plan), [Array(Dyn), TypeRef], helper -> helper.retypeTo(element, 0, 1),
					Array(Dyn));
			if (adopted.exists(id)) {
				shared(adoptableName(element, plan), [Array(Dyn)], helper -> helper.adoptableAs(element, 0), Bool);
				shared(adoptName(element, plan), [Array(Dyn)], helper -> helper.adoptAs(element, 0), Array(Dyn));
			}
		}
		if (acceptsRefIndex >= 0)
			defineShared(module, plan, program, representation, functions, acceptsRefIndex, ACCEPTS_REF,
				[Dyn, TypeRef], helper -> helper.acceptsRef(0, 1), Bool);
		if (retypeRefIndex >= 0)
			defineShared(module, plan, program, representation, functions, retypeRefIndex, RETYPE_REF,
				[Array(Dyn), TypeRef], helper -> helper.retypeRef(0, 1), Array(Dyn));
		for (native in operations)
			functions.set(native.name, new WasmGcDynamicArrays(module, plan, program, representation,
				native.arguments.length, functions).emit(module, native));
	}

	static function reserveShared(module:WasmModule, plan:WasmGcTypePlan, functions:Map<String, Int>, name:String,
			arguments:Array<IrType>, result:IrType):Int {
		var existing = functions.get(name);
		if (existing != null)
			return existing;
		var index = module.addFunction(new WasmFunction(name, plan.wasmFunctionType(arguments, result)));
		functions.set(name, index);
		return index;
	}

	static function defineShared(module:WasmModule, plan:WasmGcTypePlan, program:IrProgram,
			representation:WasmGcRepresentation, functions:Map<String, Int>, index:Int, name:String,
			arguments:Array<IrType>, build:(WasmGcDynamicArrays) -> Int, result:IrType):Void {
		var helper = new WasmGcDynamicArrays(module, plan, program, representation, arguments.length, functions),
			local = build(helper);
		if ((switch (result) {
			case Void: false;
			default: true;
		}))
			helper.body.push(LocalGet(local));
		helper.body.push(Return);
		module.setFunction(index, new WasmFunction(name, plan.wasmFunctionType(arguments, result), helper.locals,
			helper.body));
	}

	/** Adds the module function `name`, whose body `build` emits into a helper of its own, unless it exists. */
	static function addShared(module:WasmModule, plan:WasmGcTypePlan, program:IrProgram,
			representation:WasmGcRepresentation, functions:Map<String, Int>, name:String, arguments:Array<IrType>,
			build:(WasmGcDynamicArrays) -> Int, result:IrType):Int {
		var existing = functions.get(name);
		if (existing != null)
			return existing;
		var helper = new WasmGcDynamicArrays(module, plan, program, representation, arguments.length, functions),
			local = build(helper);
		if ((switch (result) {
			case Void: false;
			default: true;
		}))
			helper.body.push(LocalGet(local));
		helper.body.push(Return);
		if (name == "$value-array:runtime:get") {
			var prefix = WasmGcValueArrays.resolveForward(plan, 0);
			for (index in 0...prefix.length)
				helper.body.insert(index, prefix[index]);
		}
		var index = module.addFunction(new WasmFunction(name, plan.wasmFunctionType(arguments, result), helper.locals,
			helper.body));
		functions.set(name, index);
		return index;
	}

	/**
	 * The diagnostics functions error messages call, built on first use. They name types by testing against every
	 * class or element type, so helpers share them; expanded in each arm of an element-type dispatch they grow with the
	 * square of the types. A program whose array operations never fail a cast has no caller and gets none.
	 */
	function diagnostic(name:String):Int {
		var arguments:Array<IrType>, build:(WasmGcDynamicArrays) -> Int;
		switch name {
			case VALUE_TYPE_NAME:
				arguments = [Dyn];
				build = helper -> helper.inlineValueTypeName(0);
			case TYPE_NAME:
				arguments = [I32];
				build = helper -> helper.inlineTypeName(0);
			case CAST_MESSAGE:
				arguments = [Dyn, I32];
				build = helper -> helper.concatenate([
					helper.literal(WasmArraySemantics.MSG_CANT_CAST),
					helper.valueTypeName(0),
					helper.literal(WasmArraySemantics.MSG_TO),
					helper.typeName(1)
				]);
			default:
				throw new InternalError('Unknown Wasm GC array diagnostic "$name"');
		}
		return addShared(module, plan, program, sharedRepresentation, functions, name, arguments, build, Bytes);
	}

	static function adoptableName(element:IrType, plan:WasmGcTypePlan):String
		return "__haxeon_array_adoptable_" + plan.runtimeTypeIds.id(element);

	static function adoptName(element:IrType, plan:WasmGcTypePlan):String
		return "__haxeon_array_adopt_" + plan.runtimeTypeIds.id(element);

	/**
	 * Whether `array` has storage of `element`, or dynamic storage whose every element it accepts
	 * (`hx_array_adoptable`); the result's local.
	 */
	function adoptableAs(element:IrType, array:Int):Int {
		var result = allocateLocal(I32),
			current = elementType(array),
			length = allocateLocal(I32),
			index = allocateLocal(I32),
			valueLocal = allocateLocal(plan.valueType(Dyn)),
			ok = allocateLocal(I32),
			source = allocateLocal(storageReference(Dyn));
		push([I32Const(1), LocalSet(result), LocalGet(current), I32Const(typeId(element)), I32Eq, I32Eqz, If(null)]);
		push([LocalGet(current), I32Const(typeId(Dyn)), I32Eq, LocalSet(result), LocalGet(result), If(null)]);
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
		push(loadStorage(array, Dyn).concat([LocalSet(source)]));
		forEach(index, length, () -> {
			push([LocalGet(source), LocalGet(index), ArrayGet(plan.arrayStorageType(Dyn)), LocalSet(valueLocal)]);
			if (plan.usesSharedAnyStorage(element))
				push([
					LocalGet(valueLocal),
					I32Const(typeId(element)),
					Call(WasmModuleSupport.requiredFunctionIndex(functions, ACCEPTS_REF)),
					LocalSet(ok)
				]);
			else
				accepts(element, valueLocal, ok);
			push([LocalGet(ok), LocalGet(result), I32And, LocalSet(result)]);
		});
		push([End, End]);
		return result;
	}

	/** Gives `array`, which `adoptableAs` accepted for `element`, that element type if its storage is dynamic. */
	function adoptAs(element:IrType, array:Int):Int {
		push(WasmGcValueArrays.resolveForward(plan, array));
		var result = allocateLocal(plan.valueType(Array(Dyn))),
			current = elementType(array),
			retypeFn = plan.usesSharedAnyStorage(element) ? RETYPE_REF : retypeName(element, plan);
		push([LocalGet(array), LocalSet(result)]);
		push([LocalGet(current), I32Const(typeId(Dyn)), I32Eq, If(null)]);
		push([
			LocalGet(array),
			I32Const(typeId(element)),
			Call(WasmModuleSupport.requiredFunctionIndex(functions, retypeFn)),
			LocalSet(result),
			End
		]);
		return result;
	}

	/** Nominal scalar enums always use lane bridges, never the ordinary primitive boxing arms. */
	static function ordinaryElements(plan:WasmGcTypePlan):Array<IrType>
		return [for (element in plan.arrayElementTypes())
			if (!(switch element {
				case EnumTag(_): true;
				default: false;
			})) element];

	function new(module:WasmModule, plan:WasmGcTypePlan, program:IrProgram, gcRepresentation:WasmGcRepresentation,
			argumentCount:Int,
			functions:Map<String, Int>) {
		this.module = module;
		this.plan = plan;
		this.functions = functions;
		this.program = program;
		sharedRepresentation = gcRepresentation;
		elements = ordinaryElements(plan);
		throws = WasmModuleSupport.hasExceptions(program);
		nextLocal = argumentCount;
		representation = gcRepresentation.forFunction({
			allocateLocal: allocateLocal,
			exceptionTag: throws ? 0 : null,
			body: null
		});
	}

	function allocateLocal(type:WasmValueType):Int {
		locals.push({type: type});
		return nextLocal++;
	}

	function emit(module:WasmModule, native:IrNative):Int {
		var onlyAnyWrapper = native.name == "__array_alloc_typed_ref"
			&& plan.arrayAnyWrapperTypeIndex >= 0
			&& !elements.any(e -> !plan.usesSharedAnyStorage(e));
		var result = (switch (native.result) {
			case Void: true;
			default: false;
		}) ? -1 : allocateLocal(onlyAnyWrapper ? Ref({nullable: true, heap: Type(plan.arrayAnyWrapperTypeIndex)})
			: plan.valueType(native.result));
		if (plan.arrayAnyWrapperTypeIndex >= 0
			&& WasmArraySemantics.needsDynamicArrayForwardResolution(native.name)) {
			push(WasmGcValueArrays.resolveForward(plan, 0));
			if (native.name == "__array_concat_any")
				push(WasmGcValueArrays.resolveForward(plan, 1));
		}
		var valueOp = WasmArraySemantics.valueOperationSpec(native.name);
		if (valueOp != null) {
			valueOperation(valueOp.operation, 0, valueOp.positioned ? [1] : [], valueOp.positioned ? 2 : 1, result);
		} else {
			var takeOp = WasmArraySemantics.takeOperationSpec(native.name);
			if (takeOp != null) {
				take(takeOp.operation, takeOp.emptyMessage, takeOp.emptyFailure, 0, result);
			} else {
				var storageOp = WasmArraySemantics.storageOperationSpec(native.name);
				if (storageOp != null) {
					storageOperation(storageOp.operation, storageOp.lane, 0,
						[for (i in 0...storageOp.extraArgCount) i + 1], Array(Dyn), result);
				} else {
					switch native.name {
						case "__array_alloc_typed_ref":
							allocTypedRef(0, 1, result);
						case "__array_check_cast":
							checkCast(0, 1, result);
						case "__array_get_any":
							get(0, 1, result);
						case "__array_set_any":
							set(0, 1, 2);
						case "__array_remove_at_any":
							removeAt(0, 1);
						case "__array_concat_any":
							concat(0, 1, result);
						case "__array_reverse_any":
							reverse(0);
						case "__array_resize_any":
							resize(0, 1);
						default:
							throw new InternalError('Unknown Wasm GC dynamic array operation "${native.name}"');
					}
				}
			}
		}
		if (result >= 0)
			body.push(LocalGet(result));
		body.push(Return);
		var fnType = plan.wasmFunctionType(native.arguments, native.result);
		if (onlyAnyWrapper)
			fnType = {
				parameters: fnType.parameters,
				results: [Ref({nullable: true, heap: Type(plan.arrayAnyWrapperTypeIndex)})]
			};
		return module.addFunction(new WasmFunction(native.name, fnType, locals, body));
	}

	// Emission helpers.

	inline function push(instructions:Array<WasmInstruction>):Void
		for (instruction in instructions)
			body.push(instruction);

	static function handled(result:WasmLoweringResult):Array<WasmInstruction>
		return switch result {
			case Handled(instructions): instructions;
			case UseDefault: throw new InternalError("Wasm GC representation declined a dynamic array operation");
		};

	inline function typeId(type:IrType):Int
		return plan.runtimeTypeIds.id(type);

	static function value(type:IrType):IrValue
		return new IrValue(-1, "dynamic-array-operand", type);

	function wrapper():Int
		return plan.arrayType(Dyn);

	function storageReference(element:IrType):WasmValueType
		return Ref(plan.arrayStorageReference(element));

	function loadField(array:Int, field:Int):Array<WasmInstruction>
		return [LocalGet(array), StructGet(wrapper(), field)];

	function loadStorage(array:Int, element:IrType):Array<WasmInstruction> {
		var typedWrapper = plan.arrayWrapperType(element);
		return [
			LocalGet(array),
			RefCast({nullable: false, heap: Type(typedWrapper)}),
			StructGet(typedWrapper, WasmGcTypePlan.arrayDataFieldIndex())
		];
	}

	function elementType(array:Int):Int {
		var local = allocateLocal(I32);
		push(loadField(array, WasmGcTypePlan.arrayElementTypeFieldIndex()));
		body.push(LocalSet(local));
		return local;
	}

	/**
	 * Branch on a runtime element type id, with one arm per key of `keyOf`, collapsing element types matching
	 * `usesDefault` onto one fallthrough arm (`defaultRepresentative`) with zero per-type equality tests so dispatch
	 * stays O(non-default types) in code size.
	 */
	function dispatchGroupedWithDefault(typeLocal:Int, keyOf:(IrType) -> String, usesDefault:(IrType) -> Bool,
			defaultRepresentative:IrType, arm:(IrType) -> Void, ?except:IrType):Void {
		var groups:Array<Array<IrType>> = [], byKey:Map<String, Array<IrType>> = [], hasDefault = false;
		for (element in elements) {
			if (except != null && typeId(element) == typeId(except))
				continue;
			if (usesDefault(element)) {
				hasDefault = true;
				continue;
			}
			var key = keyOf(element), members = byKey.get(key);
			if (members == null) {
				members = [];
				byKey.set(key, members);
				groups.push(members);
			}
			members.push(element);
		}
		if (groups.length == 0) {
			if (hasDefault)
				arm(defaultRepresentative);
			else
				body.push(Unreachable);
			return;
		}
		body.push(Block(null));
		for (members in groups) {
			for (i in 0...members.length) {
				push([LocalGet(typeLocal), I32Const(typeId(members[i])), I32Eq]);
				if (i > 0)
					body.push(I32Or);
			}
			body.push(If(null));
			arm(members[0]);
			push([Br(1), End]);
		}
		if (hasDefault)
			arm(defaultRepresentative);
		else
			body.push(Unreachable);
		body.push(End);
	}

	/**
	 * Like `dispatchCalls`, collapsing all `usesDefault` element types onto one shared fallthrough helper (`defaultSuffix`).
	 */
	function dispatchCallsWithDefault(operation:String, typeLocal:Int, keyOf:(IrType) -> String,
			usesDefault:(IrType) -> Bool, defaultRepresentative:IrType, defaultSuffix:String,
			arguments:Array<{local:Int, type:IrType}>, resultType:IrType, result:Int,
			emit:(WasmGcDynamicArrays, IrType) -> Int):Void
		dispatchGroupedWithDefault(typeLocal, keyOf, usesDefault, defaultRepresentative, element -> {
			for (argument in arguments)
				body.push(LocalGet(argument.local));
			var helperName = usesDefault(element) ? '__haxeon_array_${operation}_$defaultSuffix'
				: '__haxeon_array_${operation}_${typeId(element)}';
			body.push(Call(addShared(module, plan, program, sharedRepresentation, functions, helperName,
				[for (argument in arguments) argument.type], helper -> emit(helper, element), resultType)));
			if (result >= 0)
				body.push(LocalSet(result));
		});

	/** Element types with one key hold their elements in storage of one Wasm type, moved without looking at them. */
	function storageKey(element:IrType):String
		return ValueText.of(plan.arrayStorageType(element));

	/** Element types with one key encode a value the same way (`encode`), into the same storage. */
	function encodeKey(element:IrType):String {
		var nested = WasmArraySemantics.nestedElement(element, true);
		return readGroupKey(element) + (nested == null ? "" : ":" + typeId(nested));
	}

	function readGroupKey(element:IrType):String {
		return switch plan.valueType(element) {
			case Ref(_): "ref:" + plan.arrayStorageType(element);
			default: "prim:" + ValueText.of(element);
		};
	}

	/** Counted loop over `0 ... length`; `index` holds the position inside `each`. */
	function forEach(index:Int, length:Int, each:() -> Void):Void {
		push([
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]);
		each();
		push([LocalGet(index), I32Const(1), I32Add, LocalSet(index), Br(0), End, End]);
	}

	/** Lowers a runtime operation inline, or calls the module function that implements it, such as Std.string. */
	function lower(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):Void {
		var actualLocals = argumentLocals;
		if (name.startsWith("__array_") && !isOperation(name)) {
			var copied:Null<Array<Int>> = null;
			for (i in 0...arguments.length) {
				switch arguments[i].type {
					case Array(element) if (!plan.isBaseWrapperArrayElement(element)):
						var typedWrapper = plan.arrayWrapperType(element),
							typedLocal = allocateLocal(Ref({nullable: false, heap: Type(typedWrapper)}));
						push([
							LocalGet(argumentLocals[i]),
							RefCast({nullable: false, heap: Type(typedWrapper)}),
							LocalSet(typedLocal)
						]);
						if (copied == null)
							copied = argumentLocals.copy();
						copied[i] = typedLocal;
					default:
				}
			}
			if (copied != null)
				actualLocals = copied;
		}
		switch representation.lowerRuntimeCall(name, output, arguments, outputLocal, actualLocals) {
			case Handled(instructions):
				push(instructions);
			case UseDefault:
				var index = functions.get(name);
				if (index == null)
					throw new InternalError('Wasm GC dynamic array helper has no lowering or function for "$name"');
				for (local in actualLocals)
					body.push(LocalGet(local));
				body.push(Call(index));
				if ((switch (output.type) {
					case Void: false;
					default: true;
				}))
					body.push(LocalSet(outputLocal));
		}
	}

	function concrete(operation:String, element:IrType):String
		return '__array_${operation}_${WasmGcRepresentation.arrayNativeSuffix(element)}';

	// Diagnostics.

	function literal(text:String):Int {
		var local = allocateLocal(plan.valueType(Bytes));
		push(handled(representation.constantString(text, local, [])));
		return local;
	}

	function concatenate(parts:Array<Int>):Int {
		var result = parts[0];
		for (index in 1...parts.length) {
			var joined = allocateLocal(plan.valueType(Bytes));
			lower("__string_concat", value(Bytes), [value(Bytes), value(Bytes)], joined, [result, parts[index]]);
			result = joined;
		}
		return result;
	}

	/** Raises `failure` with the message in local `message` (`std.RuntimeError.raise`), or traps when the program cannot throw. */
	function raise(message:Int, failure:WasmRuntimeFailure):Void {
		var raise = throws ? functions.get(StdlibNames.RUNTIME_ERROR_RAISE) : null;
		push(raise == null ? [Unreachable] : [I32Const(failure.kind()), LocalGet(message), Call(raise), Unreachable]);
	}

	function raiseText(text:String, failure:WasmRuntimeFailure):Void
		raise(literal(text), failure);

	function raiseMismatch(fromType:Int, toType:Int):Void
		raise(concatenate([
			literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH),
			typeName(fromType),
			literal(WasmArraySemantics.MSG_ARROW),
			typeName(toType)
		]), ElementTypeMismatch);

	/** Validate `valueLocal` against a value-array's accepts bridge inside an already-tested value-array branch. */
	function emitValueArrayAcceptsCheck(array:Int, valueLocal:Int):Void {
		var wrapper = plan.valueArrayWrapperTypeIndex,
			closure = allocateLocal(Ref({nullable: true, heap: Type(plan.closureTypeIndex)})),
			accepts = module.typeIndex(plan.wasmFunctionType([Dyn], Bool));
		push([
			LocalGet(array),
			RefCast({nullable: false, heap: Type(wrapper)}),
			StructGet(wrapper, WasmGcTypePlan.VALUE_ARRAY_ACCEPTS_BRIDGE_FIELD),
			LocalSet(closure),
			LocalGet(closure),
			RefIsNull,
			If(null)
		]);
		raiseText("Missing inline value array type bridge", InvalidValueArrayLayout);
		push([
			End,
			LocalGet(valueLocal),
			LocalGet(closure),
			RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
			StructGet(plan.closureTypeIndex, 0),
			I32Const(1),
			I32ShrU,
			CallIndirect(accepts),
			I32Eqz,
			If(null)
		]);
		raiseText("Array element type mismatch", ElementTypeMismatch);
		push([End]);
	}

	/** Dispatch directly to `lane` when `array` is a value array and the lane runtime is linked. */
	function emitValueArrayLaneDispatch(array:Int, args:Array<Int>, lane:IrValueLaneRole):Void {
		if (!compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions))
			return;
		push([
			LocalGet(array),
			RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
			If(null)
		]);
		for (arg in args)
			body.push(LocalGet(arg));
		push([
			Call(WasmModuleSupport.requiredFunctionIndex(functions, IrValueLaneRuntime.name(lane))),
			Return,
			End
		]);
	}

	static inline final TYPE_NAME = WasmArraySemantics.TYPE_NAME_HELPER;
	static inline final CAST_MESSAGE = WasmArraySemantics.CAST_MESSAGE_HELPER;

	/** Name of the element type a runtime type id denotes, from the module's shared function. */
	function typeName(typeLocal:Int):Int
		return callShared(TYPE_NAME, [typeLocal]);

	function inlineTypeName(typeLocal:Int):Int {
		var result = allocateLocal(plan.valueType(Bytes)),
			gc = sharedRepresentation.gc,
			named:Array<IrType> = WasmArraySemantics.CORE_NAMED_TYPES.copy(),
			seen:Map<Int, Bool> = [for (type in named) typeId(type) => true];
		for (element in elements)
			if (!seen.exists(typeId(element))) {
				seen.set(typeId(element), true);
				named.push(element);
			}
		push(handled(representation.constantString("Object", result, [])));
		var liveClass:Map<String, Bool> = [],
			classIds = program.classIds.ids,
			hasClassTable = false;
		if (plan.objectRootTypeIndex >= 0 && plan.runtimeTypeIds.classHashes.length > 0) {
			var live = WasmRuntimeSupport.collectLiveRuntimeTypes(program, fn -> functions.exists(fn.name));
			for (object in program.objects)
				if (!object.isValue && plan.hasObjectType(object.name)
					&& !WasmGcContext.isSyntheticRuntimeObject(object)
					&& (live.reflects || live.objects.exists(object.name)))
					liveClass.set(object.name, true);
			var classId = allocateLocal(I32),
				entry = allocateLocal(I32),
				lookup = gc.emitClassNameLookup(classId, entry, result);
			if (lookup.length > 0) {
				hasClassTable = true;
				push([
					LocalGet(typeLocal),
					I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
					I32Sub,
					LocalSet(classId)
				]);
				push(lookup);
			}
		}
		var sparse:Array<{id:Int, name:String}> = [];
		for (type in named) {
			var coveredByClassTable = hasClassTable && switch type {
				case Obj(nameSym):
					var name = nameSym.name();
					classIds.exists(name) && liveClass.exists(name);
				default: false;
			};
			if (!coveredByClassTable)
				sparse.push({id: typeId(type), name: WasmArraySemantics.staticTypeName(type)});
		}
		push(gc.emitSparseObjectNameLookup(typeLocal, sparse, allocateLocal, result));
		return result;
	}

	static inline final VALUE_TYPE_NAME = WasmArraySemantics.VALUE_TYPE_NAME_HELPER;

	/** Name of a dynamic value's runtime type, from the module's shared function. */
	function valueTypeName(valueLocal:Int):Int
		return callShared(VALUE_TYPE_NAME, [valueLocal]);

	function callShared(name:String, arguments:Array<Int>):Int {
		var result = allocateLocal(plan.valueType(Bytes));
		for (argument in arguments)
			body.push(LocalGet(argument));
		body.push(Call(diagnostic(name)));
		body.push(LocalSet(result));
		return result;
	}

	function inlineValueTypeName(valueLocal:Int):Int {
		var result = allocateLocal(plan.valueType(Bytes)),
			gc = sharedRepresentation.gc;
		function when(test:Array<WasmInstruction>, name:String):Void {
			push([LocalGet(valueLocal)].concat(test).concat([If(null)]));
			push(handled(representation.constantString(name, result, [])));
			body.push(End);
		}
		push(handled(representation.constantString("Object", result, [])));
		var live = WasmRuntimeSupport.collectLiveRuntimeTypes(program, fn -> functions.exists(fn.name)),
			classIds = program.classIds.ids,
			root = plan.objectRootTypeIndex;
		if (root >= 0) {
			var classId = allocateLocal(I32),
				entry = allocateLocal(I32),
				count = plan.runtimeTypeIds.classHashes.length,
				sparseObjects:Array<{id:Int, name:String}> = [];
			for (object in program.objects)
				if (!object.isValue && plan.hasObjectType(object.name) && !classIds.exists(object.name)
					&& !WasmGcContext.isSyntheticRuntimeObject(object)
					&& (live.reflects || live.objects.exists(object.name)))
					sparseObjects.push({
						id: plan.runtimeTypeIds.id(Obj(compiler.core.Symbol.SymbolTable.intern(object.name))),
						name: WasmModuleSupport.runtimeClassName(object.name)
					});
			var typeIdLocal = sparseObjects.length > 0 ? allocateLocal(I32) : -1;
			push([
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(root)}),
				If(null),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(root)}),
				StructGet(root, 0)
			]);
			if (typeIdLocal >= 0)
				body.push(LocalTee(typeIdLocal));
			push([
				I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
				I32Sub,
				LocalSet(classId)
			]);
			push(gc.emitClassNameLookup(classId, entry, result));
			if (sparseObjects.length > 0) {
				if (count > 0)
					push([LocalGet(classId), I32Const(count), I32LtU, I32Eqz, If(null)]);
				push(gc.emitSparseObjectNameLookup(typeIdLocal, sparseObjects, allocateLocal, result));
				if (count > 0)
					body.push(End);
			}
			body.push(Else);
		}
		if (plan.enumRootTypeIndex >= 0) {
			var enumIdLocal = allocateLocal(I32),
				entryLocal = allocateLocal(I32),
				lookup = gc.emitEnumNameLookup(enumIdLocal, entryLocal, result);
			if (lookup.length > 0) {
				push([
					LocalGet(valueLocal),
					RefTest({nullable: false, heap: Type(plan.enumRootTypeIndex)}),
					If(null),
					LocalGet(valueLocal),
					RefCast({nullable: false, heap: Type(plan.enumRootTypeIndex)}),
					StructGet(plan.enumRootTypeIndex, WasmGcTypePlan.ENUM_META_FIELD),
					I32Const(1),
					I32ShrU,
					LocalSet(enumIdLocal)
				]);
				push(lookup);
				body.push(End);
			}
		}
		if (elements.length != 0)
			when([RefTest({nullable: false, heap: Type(wrapper())})], "Array");
		when([RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)})], "String");
		for (type in WasmArraySemantics.PRIMITIVE_BOX_TYPES)
			when([RefTest({nullable: false, heap: Type(plan.boxedPrimitiveType(type))})],
				WasmArraySemantics.staticTypeName(type));
		when([RefIsNull], "null");
		if (root >= 0)
			body.push(End);
		return result;
	}

	function raiseCast(valueLocal:Int, typeLocal:Int):Void
		raise(callShared(CAST_MESSAGE, [valueLocal, typeLocal]), InvalidCast);

	// Conversions between dynamic values and element storage.

	/** Dynamic, structural and abstract storage holds anyref and converts every value unchecked. */
	static function isAnyReference(reference:WasmRefType):Bool
		return switch reference.heap {
			case compiler.backend.wasm.WasmTypes.WasmHeapType.Any: true;
			default: false;
		};

	/** Push the payload of a boxed primitive, converted to the element's Wasm value type. */
	function unboxAs(valueLocal:Int, box:IrType, element:IrType):Array<WasmInstruction> {
		var boxType = plan.boxedPrimitiveType(box),
			load:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(boxType)}),
				StructGet(boxType, 0)
			];
		var target = plan.valueType(element), source = plan.valueType(box);
		var convert:Array<WasmInstruction> = switch [source, target] {
			case [I32, I32]: (switch (element) {
					case Bool: true;
					default: false;
				}) ? [I32Eqz, I32Eqz] : [];
			case [I64, I32]: [I32WrapI64];
			case [F64, I32]: [I32FromF64];
			case [I32, I64]: [I64ExtendI32S];
			case [I64, I64]: [];
			case [F64, I64]: [I64FromF64];
			case [I32, F64]: [F64ConvertI32S];
			case [I64, F64]: [F64ConvertI64S];
			case [F64, F64]: [];
			case [I32, F32]: [F64ConvertI32S, F32DemoteF64];
			case [I64, F32]: [F64ConvertI64S, F32DemoteF64];
			case [F64, F32]: [F32DemoteF64];
			default: throw new InternalError('Unsupported Wasm GC dynamic array conversion from $box to $element');
		};
		return load.concat(convert);
	}

	function isBox(valueLocal:Int, box:IrType):Array<WasmInstruction>
		return [
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.boxedPrimitiveType(box))})
		];

	/**
	 * Convert a dynamic value for storage of `element` (`hx_any_encode`): primitive storage
	 * unboxes numbers as a dynamic cast would, reference storage checks the value's runtime type.
	 */
	function encode(element:IrType, valueLocal:Int, typeLocal:Int):Int {
		var target = plan.valueType(element), result = allocateLocal(target);
		switch target {
			case Ref(reference) if (isAnyReference(reference)):
				push([LocalGet(valueLocal), LocalSet(result)]);
			case Ref(reference):
				push([
					LocalGet(valueLocal),
					RefIsNull,
					If(null),
					RefNull(reference.heap),
					LocalSet(result),
					Else
				]);
				push([LocalGet(valueLocal), RefTest({nullable: false, heap: reference.heap}), If(null)]);
				push([LocalGet(valueLocal), RefCast(reference), LocalSet(result)]);
				var nested = WasmArraySemantics.nestedElement(element, true);
				if (nested != null) {
					// Storage of arrays of `nested` holds only such arrays: one still dynamic takes the type, another is rejected.
					push([
						LocalGet(result),
						Call(WasmModuleSupport.requiredFunctionIndex(functions, adoptableName(nested, plan))),
						I32Eqz,
						If(null)
					]);
					var nestedType = allocateLocal(I32);
					push([I32Const(typeId(nested)), LocalSet(nestedType)]);
					raiseMismatch(elementType(result), nestedType);
					push([
						End,
						LocalGet(result),
						Call(WasmModuleSupport.requiredFunctionIndex(functions, adoptName(nested, plan))),
						RefCast(reference),
						LocalSet(result)
					]);
				}
				body.push(Else);
				raiseCast(valueLocal, typeLocal);
				push([End, End]);
			default:
				var helper = primitiveEncodeHelper(target);
				push([LocalGet(valueLocal), LocalGet(typeLocal), Call(helper)]);
				if (element.match(Bool))
					push([I32Eqz, I32Eqz]);
				body.push(LocalSet(result));
		}
		return result;
	}

	function primitiveEncodeHelper(target:WasmValueType):Int {
		var canonical:IrType = switch target {
			case I32: I32;
			case I64: I64;
			case F64: F64;
			case F32: F32;
			default: throw new InternalError('Unsupported Wasm GC primitive encode target $target');
		};
		var name = WasmArraySemantics.encodeHelperName(target);
		return addShared(module, plan, program, sharedRepresentation, functions, name, [Dyn, TypeRef], helper -> {
			var result = helper.allocateLocal(target);
			helper.push([LocalGet(0), RefIsNull, If(null)]);
			helper.push(helper.representation.zeroValue(canonical));
			helper.push([LocalSet(result), Else]);
			var opened = 0;
			for (box in WasmArraySemantics.PRIMITIVE_BOX_TYPES) {
				helper.push(helper.isBox(0, box).concat([If(null)]));
				helper.push(helper.unboxAs(0, box, canonical));
				helper.push([LocalSet(result), Else]);
				opened++;
			}
			helper.raiseCast(0, 1);
			for (_ in 0...opened)
				helper.body.push(End);
			helper.body.push(End);
			result;
		}, canonical);
	}

	/**
	 * True when a dynamic value converts to `element` without changing its meaning
	 * (`hx_array_accepts`): Int storage never truncates a Float, only Bool fills Bool storage.
	 */
	function accepts(element:IrType, valueLocal:Int, result:Int):Void {
		switch plan.valueType(element) {
			case Ref(reference) if (isAnyReference(reference)):
				push([I32Const(1), LocalSet(result)]);
			case Ref(reference):
				push([
					LocalGet(valueLocal),
					RefIsNull,
					LocalGet(valueLocal),
					RefTest({nullable: false, heap: reference.heap}),
					I32Or,
					LocalSet(result)
				]);
				var nested = WasmArraySemantics.nestedElement(element, true);
				if (nested != null)
					// An array held where arrays of `nested` are stored must have, or be able to take, that storage.
					push([
						LocalGet(valueLocal),
						RefIsNull,
						I32Eqz,
						LocalGet(result),
						I32And,
						If(null),
						LocalGet(valueLocal),
						RefCast(reference),
						Call(WasmModuleSupport.requiredFunctionIndex(functions, adoptableName(nested, plan))),
						LocalSet(result),
						End
					]);
			default:
				var boxes = WasmArraySemantics.acceptedPrimitiveBoxes(element);
				push([I32Const(0), LocalSet(result)]);
				for (box in boxes)
					push(isBox(valueLocal, box).concat([LocalGet(result), I32Or, LocalSet(result)]));
		}
	}

	/** Box a stored element as a dynamic value (`hx_any_read`): a sized number at its width (ADR 0024 decision 5). */
	function box(element:IrType, elementLocal:Int):Int {
		var result = allocateLocal(plan.valueType(Dyn));
		push(handled(representation.toDynamic(value(element), result, elementLocal)));
		return result;
	}

	/** Read element `index` of `element` storage and box it. */
	function read(element:IrType, array:Int, index:Int):Int {
		var stored = allocateLocal(plan.valueType(element));
		push(loadStorage(array, element).concat([
			LocalGet(index),
			plan.arrayElementGet(element),
			LocalSet(stored)
		]));
		return box(element, stored);
	}

	/**
	 * Shared runtime acceptance test for all reference element types that share `(array (mut anyref))` storage.
	 * Classes with dense class ids are checked in O(1) via `module.classSubtreeEnds`, independent of class count.
	 */
	function acceptsRef(valueLocal:Int, typeLocal:Int):Int {
		var result = allocateLocal(I32),
			gc = sharedRepresentation.gc,
			classCount = plan.runtimeTypeIds.classHashes.length,
			staticData = gc.globals.get(WasmGcRepresentation.STATIC_DATA_GLOBAL),
			byClassId = module.classSubtreeEnds >= 0 && plan.objectRootTypeIndex >= 0 && classCount > 0
				&& staticData != null;
		push([LocalGet(valueLocal), RefIsNull, If(null), I32Const(1), Return, End]);
		if (byClassId && staticData != null) {
			var staticDataIndex:Int = staticData,
				root = plan.objectRootTypeIndex,
				base = compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE,
				targetClassId = allocateLocal(I32),
				valueClassId = allocateLocal(I32);
			push([
				LocalGet(typeLocal),
				I32Const(base),
				I32Sub,
				LocalTee(targetClassId),
				I32Const(classCount),
				I32LtU,
				If(null),
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(root)}),
				If(null),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(root)}),
				StructGet(root, 0),
				I32Const(base),
				I32Sub,
				LocalTee(valueClassId),
				I32Const(classCount),
				I32LtU,
				If(null),
				LocalGet(valueClassId),
				LocalGet(targetClassId),
				I32Sub,
				GlobalGet(staticDataIndex),
				LocalGet(targetClassId),
				I32Const(module.classSubtreeEnds >> 2),
				I32Add,
				ArrayGet(plan.staticDataTypeIndex),
				LocalGet(targetClassId),
				I32Sub,
				I32LtU,
				Return,
				End,
				End,
				I32Const(0),
				Return,
				End
			]);
		}
		var hasBytes = false,
			hasNativePointer = false,
			hasPlainArray = false,
			functionTypeIds:Array<Int> = [],
			nonClassObjects:Array<{type:IrType, wasmType:Int}> = [],
			enumElements:Array<{type:IrType, wasmType:Int}> = [],
			iterators:Array<{type:IrType, wasmType:Int}> = [],
			nestedArrays:Array<{type:IrType, nested:IrType}> = [],
			interfaces:Array<{type:IrType, name:String}> = [],
			declaredInterfaces:Map<String, Bool> = [for (decl in program.interfaces) decl.name => true],
			classIds = program.classIds.ids,
			seenIds:Map<Int, Bool> = [];
		for (element in elements) {
			if (!plan.usesSharedAnyStorage(element))
				continue;
			var id = typeId(element);
			if (id == typeId(Dyn) || seenIds.exists(id))
				continue;
			seenIds.set(id, true);
			switch element {
				case Bytes:
					hasBytes = true;
				case Abstract(sym) if (sym == IrTypeTools.NATIVE_POINTER):
					hasNativePointer = true;
				case Function(_, _):
					functionTypeIds.push(id);
				case Obj(nameSym):
					var name = nameSym.name();
					if ((!byClassId || !classIds.exists(name)) && plan.hasObjectType(name))
						nonClassObjects.push({type: element, wasmType: plan.objectType(name)});
				case Enum(nameSym):
					var name = nameSym.name();
					if (plan.hasEnumType(name))
						enumElements.push({type: element, wasmType: plan.enumType(name)});
				case Iterator(inner):
					iterators.push({type: element, wasmType: plan.iteratorType(inner)});
				case Array(_):
					var nested = WasmArraySemantics.nestedElement(element, true);
					if (nested == null)
						hasPlainArray = true;
					else
						nestedArrays.push({type: element, nested: nested});
				case Virtual(nameSym):
					var name = nameSym.name();
					if (declaredInterfaces.exists(name))
						interfaces.push({type: element, name: name});
				default:
			}
		}
		function emitRefTestArm(id:Int, wasmType:Int):Void {
			push([
				LocalGet(typeLocal),
				I32Const(id),
				I32Eq,
				If(null),
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(wasmType)}),
				Return,
				End
			]);
		}
		if (hasBytes)
			emitRefTestArm(typeId(Bytes), plan.bytesTypeIndex);
		if (hasNativePointer)
			emitRefTestArm(typeId(Abstract(IrTypeTools.NATIVE_POINTER)), plan.nativePointerTypeIndex);
		if (functionTypeIds.length > 0) {
			var isFn = allocateLocal(I32);
			push(gc.emitSparseIdSetTest(typeLocal, functionTypeIds, allocateLocal, isFn));
			push([
				LocalGet(isFn),
				If(null),
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(plan.closureTypeIndex)}),
				Return,
				End
			]);
		}
		if (hasPlainArray)
			emitRefTestArm(typeId(Array(Dyn)), wrapper());
		for (entry in nestedArrays) {
			push([
				LocalGet(typeLocal),
				I32Const(typeId(entry.type)),
				I32Eq,
				If(null),
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(wrapper())}),
				If(null),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(wrapper())}),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, adoptableName(entry.nested, plan))),
				Return,
				End,
				I32Const(0),
				Return,
				End
			]);
		}
		for (entry in nonClassObjects)
			emitRefTestArm(typeId(entry.type), entry.wasmType);
		if (enumElements.length > 0 && plan.enumRootTypeIndex >= 0) {
			var enumTypeIds = [for (entry in enumElements) typeId(entry.type)],
				isEnumTarget = allocateLocal(I32);
			push(gc.emitSparseIdSetTest(typeLocal, enumTypeIds, allocateLocal, isEnumTarget));
			push([LocalGet(isEnumTarget), If(null)]);
			push(gc.emitEnumTypeTest(valueLocal, typeLocal));
			push([I32Const(0), Return, End]);
		}
		for (entry in iterators)
			emitRefTestArm(typeId(entry.type), entry.wasmType);
		if (interfaces.length > 0) {
			var typeTestFn = functions.get("__std_is_of_type");
			for (entry in interfaces) {
				push([LocalGet(typeLocal), I32Const(typeId(entry.type)), I32Eq, If(null)]);
				if (typeTestFn != null) {
					push([LocalGet(valueLocal), LocalGet(typeLocal), Call(typeTestFn), Return]);
				} else {
					var implementors = plan.interfaceImplementors(entry.name);
					if (implementors.length == 0) {
						push([I32Const(0), Return]);
					} else {
						for (i in 0...implementors.length) {
							push([LocalGet(valueLocal), RefTest({nullable: false, heap: Type(implementors[i])})]);
							if (i > 0)
								body.push(I32Or);
						}
						push([Return]);
					}
				}
				body.push(End);
			}
		}
		// Dynamic, structural, and abstract reference storage accepts any value unchecked.
		push([I32Const(1), LocalSet(result)]);
		return result;
	}

	/** Shared reference encoder: validates `valueLocal` against `typeLocal` (and adopts nested arrays) before storing into `anyref` storage. */
	function encodeRefHelper():Int {
		return addShared(module, plan, program, sharedRepresentation, functions, ENCODE_REF, [Dyn, TypeRef], helper -> {
			var valueLocal = 0, typeLocal = 1;
			helper.push([LocalGet(valueLocal), RefIsNull, If(null), RefNull(Any), Return, End]);
			var seenNested:Map<Int, Bool> = [];
			for (element in helper.elements) {
				var nested = WasmArraySemantics.nestedElement(element, true);
				if (nested == null || !helper.plan.usesSharedAnyStorage(element))
					continue;
				var id = helper.typeId(element);
				if (seenNested.exists(id))
					continue;
				seenNested.set(id, true);
				var arr = helper.allocateLocal(Ref({nullable: false, heap: Type(helper.wrapper())}));
				helper.push([
					LocalGet(typeLocal),
					I32Const(id),
					I32Eq,
					If(null),
					LocalGet(valueLocal),
					RefTest({nullable: false, heap: Type(helper.wrapper())}),
					I32Eqz,
					If(null)
				]);
				helper.raiseCast(valueLocal, typeLocal);
				helper.push([
					End,
					LocalGet(valueLocal),
					RefCast({nullable: false, heap: Type(helper.wrapper())}),
					LocalTee(arr),
					Call(WasmModuleSupport.requiredFunctionIndex(helper.functions, adoptableName(nested, helper.plan))),
					I32Eqz,
					If(null)
				]);
				var nestedType = helper.allocateLocal(I32);
				helper.push([I32Const(helper.typeId(nested)), LocalSet(nestedType)]);
				helper.raiseMismatch(helper.elementType(arr), nestedType);
				helper.push([
					End,
					LocalGet(arr),
					Call(WasmModuleSupport.requiredFunctionIndex(helper.functions, adoptName(nested, helper.plan))),
					Return,
					End
				]);
			}
			helper.push([
				LocalGet(valueLocal),
				LocalGet(typeLocal),
				Call(WasmModuleSupport.requiredFunctionIndex(helper.functions, ACCEPTS_REF)),
				I32Eqz,
				If(null)
			]);
			helper.raiseCast(valueLocal, typeLocal);
			helper.push([End]);
			valueLocal;
		}, Dyn);
	}

	function callEncodeRef(valueLocal:Int, typeLocal:Int):Int {
		var result = allocateLocal(plan.valueType(Dyn));
		push([LocalGet(valueLocal), LocalGet(typeLocal), Call(encodeRefHelper()), LocalSet(result)]);
		return result;
	}

	/**
	 * Retype dynamic storage `array` in place to any reference element type `target` sharing `(array (mut anyref))`:
	 * validate every element via `__haxeon_array_accepts_ref`, adopt nested array elements when needed, then set the
	 * wrapper's element type field without allocating or copying backing storage.
	 */
	function retypeRef(array:Int, target:Int):Int {
		push(WasmGcValueArrays.resolveForward(plan, array));
		var length = allocateLocal(I32),
			index = allocateLocal(I32),
			valueLocal = allocateLocal(plan.valueType(Dyn)),
			source = allocateLocal(storageReference(Dyn)),
			dynamicStorage = plan.arrayStorageType(Dyn);
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
		push(loadStorage(array, Dyn).concat([LocalSet(source)]));
		forEach(index, length, () -> {
			push([
				LocalGet(source),
				LocalGet(index),
				ArrayGet(dynamicStorage),
				LocalSet(valueLocal),
				LocalGet(valueLocal),
				LocalGet(target),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, ACCEPTS_REF)),
				I32Eqz,
				If(null)
			]);
			var indexText = allocateLocal(plan.valueType(Bytes)),
				intString = functions.get(StdlibNames.WASM_STRINGS_INT_TO_STRING);
			if (intString != null)
				push([LocalGet(index), Call(intString), LocalSet(indexText)]);
			else
				push([Unreachable]);
			raise(concatenate([
				literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH + "Dynamic" + WasmArraySemantics.MSG_ARROW),
				typeName(target),
				literal(WasmArraySemantics.MSG_ELEMENT_PREFIX),
				indexText,
				literal(WasmArraySemantics.MSG_IS),
				valueTypeName(valueLocal),
				literal(WasmArraySemantics.MSG_CLOSE_PAREN)
			]), ElementTypeMismatch);
			body.push(End);
		});
		var seenNested:Map<Int, Bool> = [];
		for (element in elements) {
			var nested = WasmArraySemantics.nestedElement(element, true);
			if (nested == null || !plan.usesSharedAnyStorage(element))
				continue;
			var id = typeId(element);
			if (seenNested.exists(id))
				continue;
			seenNested.set(id, true);
			var adopt = WasmModuleSupport.requiredFunctionIndex(functions, adoptName(nested, plan));
			push([LocalGet(target), I32Const(id), I32Eq, If(null)]);
			forEach(index, length, () -> {
				push([
					LocalGet(source),
					LocalGet(index),
					ArrayGet(dynamicStorage),
					LocalTee(valueLocal),
					RefIsNull,
					I32Eqz,
					If(null),
					LocalGet(source),
					LocalGet(index),
					LocalGet(valueLocal),
					RefCast({nullable: false, heap: Type(wrapper())}),
					Call(adopt),
					ArraySet(dynamicStorage),
					End
				]);
			});
			body.push(End);
		}
		push([
			LocalGet(array),
			LocalGet(target),
			StructSet(wrapper(), WasmGcTypePlan.arrayElementTypeFieldIndex())
		]);
		return array;
	}

	// Natives.

	function allocTypedRef(length:Int, elementTypeLocal:Int, result:Int):Void {
		var capacity = allocateLocal(I32);
		push([LocalGet(length), I32Const(8), I32Add, LocalSet(capacity)]);
		dispatchGroupedWithDefault(elementTypeLocal, storageKey, plan.usesSharedAnyStorage, Dyn, element -> {
			var typedWrapper = plan.arrayWrapperType(element);
			push([
				LocalGet(length),
				LocalGet(elementTypeLocal),
				LocalGet(capacity),
				ArrayNewDefault(plan.arrayStorageType(element))
			]);
			if (plan.hasArrayForwardField(element))
				push([RefNull(Type(wrapper()))]);
			push([
				StructNew(typedWrapper),
				LocalSet(result)
			]);
		});
	}

	/** Concrete array views require exact storage; dynamic storage is retyped on the first view. */
	function checkCast(array:Int, target:Int, result:Int):Void {
		push([LocalGet(array), LocalSet(result), LocalGet(array), RefIsNull, I32Eqz, If(null)]);
		var current = elementType(array);
		if (plan.valueArrayWrapperTypeIndex >= 0) {
			var resolved = allocateLocal(plan.valueType(Array(Dyn))),
				isScalar = allocateLocal(I32);
			push([LocalGet(array), LocalSet(resolved)]);
			push(WasmGcValueArrays.resolveForward(plan, resolved));
			push([
				LocalGet(resolved),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null)
			]);
			var scalars:Array<IrType> = [I32, I64, F32, F64, Bool, I8, U8, I16, U16, U32, U64];
			push(sharedRepresentation.gc.emitSparseIdSetTest(target,
				[for (scalar in scalars) typeId(scalar)],
				allocateLocal, isScalar));
			push([LocalGet(isScalar), If(null)]);
			raiseMismatch(current, target);
			push([End, End]);
		}
		push([LocalGet(current), LocalGet(target), I32Eq, I32Eqz, If(null)]);
		// A checked Dynamic target denotes an open structure, which may view closed records.
		var records = elements.filter(IrTypeTools.isRecordStorage);
		if (records.length > 0) {
			var isRecord = allocateLocal(I32);
			push([LocalGet(target), I32Const(typeId(Dyn)), I32Eq, If(null)]);
			push(sharedRepresentation.gc.emitSparseIdSetTest(current, [for (record in records) typeId(record)],
				allocateLocal, isRecord));
			push([LocalGet(isRecord), If(null), LocalGet(array), Return, End, End]);
		}
		push([LocalGet(current), I32Const(typeId(Dyn)), I32Eq, If(null)]);
		retype(array, target, result);
		body.push(Else);
		raiseMismatch(current, target);
		push([End, End, End]);
	}

	/**
	 * Give dynamic storage its first concrete element type (`hx_array_retype`). Every element
	 * is validated before the array changes, then converted into new storage of the same capacity.
	 */
	function retype(array:Int, target:Int, result:Int):Void
		dispatchGroupedWithDefault(target, element -> "" + typeId(element), plan.usesSharedAnyStorage, Dyn,
			element -> push([
				LocalGet(array),
				LocalGet(target),
				Call(WasmModuleSupport.requiredFunctionIndex(functions,
					plan.usesSharedAnyStorage(element) ? RETYPE_REF : retypeName(element, plan))),
				LocalSet(result)
			]), Dyn);

	static function retypeName(element:IrType, plan:WasmGcTypePlan):String
		return "__haxeon_array_retype_" + plan.runtimeTypeIds.id(element);

	/** Retype dynamic storage `array` to `element`, whose runtime type id `target` holds. */
	function retypeTo(element:IrType, array:Int, target:Int):Int {
		push(WasmGcValueArrays.resolveForward(plan, array));
		var length = allocateLocal(I32),
			index = allocateLocal(I32),
			valueLocal = allocateLocal(plan.valueType(Dyn)),
			ok = allocateLocal(I32),
			source = allocateLocal(storageReference(Dyn)),
			dynamicStorage = plan.arrayStorageType(Dyn),
			storageType = plan.arrayStorageType(element),
			typedWrapper = plan.arrayWrapperType(element),
			anyWrapper = plan.arrayAnyWrapperTypeIndex,
			converted = allocateLocal(storageReference(element)),
			newWrapper = allocateLocal(Ref({nullable: false, heap: Type(typedWrapper)}));
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
		push(loadStorage(array, Dyn).concat([LocalSet(source)]));
		function eachValue(each:() -> Void):Void
			forEach(index, length, () -> {
				push([
					LocalGet(source),
					LocalGet(index),
					ArrayGet(dynamicStorage),
					LocalSet(valueLocal)
				]);
				each();
			});
		eachValue(() -> {
			accepts(element, valueLocal, ok);
			push([LocalGet(ok), I32Eqz, If(null)]);
			var indexText = allocateLocal(plan.valueType(Bytes)),
				intString = functions.get(StdlibNames.WASM_STRINGS_INT_TO_STRING);
			if (intString != null)
				push([
					LocalGet(index),
					Call(intString),
					LocalSet(indexText)
				]);
			else
				push([Unreachable]);
			raise(concatenate([
				literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH + "Dynamic" + WasmArraySemantics.MSG_ARROW),
				typeName(target),
				literal(WasmArraySemantics.MSG_ELEMENT_PREFIX),
				indexText,
				literal(WasmArraySemantics.MSG_IS),
				valueTypeName(valueLocal),
				literal(WasmArraySemantics.MSG_CLOSE_PAREN)
			]), ElementTypeMismatch);
			body.push(End);
		});
		push([LocalGet(source), ArrayLen, ArrayNewDefault(storageType), LocalSet(converted)]);
		eachValue(() -> {
			var encoded = encode(element, valueLocal, target);
			push([LocalGet(converted), LocalGet(index), LocalGet(encoded), ArraySet(storageType)]);
		});
		push([
			LocalGet(length),
			LocalGet(target),
			LocalGet(converted),
			StructNew(typedWrapper),
			LocalSet(newWrapper),
			LocalGet(array),
			RefCast({nullable: false, heap: Type(anyWrapper)}),
			LocalGet(newWrapper),
			StructSet(anyWrapper, WasmGcTypePlan.arrayForwardFieldIndex()),
			LocalGet(array),
			LocalGet(target),
			StructSet(wrapper(), WasmGcTypePlan.arrayElementTypeFieldIndex())
		]);
		return newWrapper;
	}

	function checkIndex(array:Int, index:Int):Void {
		push(WasmArraySemantics.indexOutOfBoundsCondition(index,
			loadField(array, WasmGcTypePlan.arrayLengthFieldIndex())).concat([If(null)]));
		raiseText(WasmArraySemantics.MSG_INDEX_OUT_OF_BOUNDS, IndexOutOfBounds);
		body.push(End);
	}

	function get(array:Int, index:Int, result:Int):Void {
		checkIndex(array, index);
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var wrapper = plan.valueArrayWrapperTypeIndex,
				closure = allocateLocal(Ref({nullable: true, heap: Type(plan.closureTypeIndex)})),
				signature = module.typeIndex(plan.wasmFunctionType([Array(Dyn), I32], Dyn));
			push([LocalGet(array), RefTest({nullable: false, heap: Type(wrapper)}), If(null)]);
			push(WasmGcValueArrays.initialized(plan));
			push([
				I32Eqz,
				If(null),
				RefNull(Any),
				Return,
				End,
				LocalGet(array),
				RefCast({nullable: false, heap: Type(wrapper)}),
				StructGet(wrapper, WasmGcTypePlan.VALUE_ARRAY_READ_BRIDGE_FIELD),
				LocalSet(closure),
				LocalGet(closure),
				RefIsNull,
				If(null)
			]);
			raiseText("Missing inline value array read bridge", InvalidValueArrayLayout);
			push([
				End,
				LocalGet(array),
				LocalGet(index),
				LocalGet(closure),
				RefCast({nullable: false, heap: Type(plan.closureTypeIndex)}),
				StructGet(plan.closureTypeIndex, 0),
				I32Const(1),
				I32ShrU,
				CallIndirect(signature),
				Return,
				End
			]);
		}
		var current = elementType(array);
		dispatchCallsWithDefault("get", current, readGroupKey, plan.usesSharedAnyStorage, Dyn, "ref",
			[{local: array, type: Array(Dyn)}, {local: index, type: I32}], Dyn, result,
			(helper, element) -> helper.read(element, 0, 1));
	}

	/** Write through the storage element type, converting first; an index outside the array raises (ADR 0031). */
	function set(array:Int, index:Int, valueLocal:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null)
			]);
			emitValueArrayAcceptsCheck(array, valueLocal);
			push([
				LocalGet(array),
				LocalGet(index),
				LocalGet(valueLocal),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, "$value-array:runtime:store-value")),
				Return,
				End
			]);
		}
		checkIndex(array, index);
		var current = elementType(array);
		dispatchCallsWithDefault("set", current, encodeKey, plan.usesSharedAnyStorage, Dyn, "ref", [
			{local: array, type: Array(Dyn)},
			{local: index, type: I32},
			{local: valueLocal, type: Dyn},
			{local: current, type: TypeRef}
		], Void, -1, (helper, element) -> {
			var encoded = helper.plan.usesSharedAnyStorage(element) ? helper.callEncodeRef(2, 3)
				: helper.encode(element, 2, 3);
			helper.push(helper.loadStorage(0, element).concat([
				LocalGet(1),
				LocalGet(encoded),
				ArraySet(plan.arrayStorageType(element))
			]));
			-1;
		});
	}

	/** push, unshift and insert: encode for the storage, then run the concrete operation. */
	function valueOperation(operation:String, array:Int, extra:Array<Int>, valueLocal:Int, result:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var position = allocateLocal(I32);
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null)
			]);
			emitValueArrayAcceptsCheck(array, valueLocal);
			if (operation == "push")
				push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(position)]));
			else
				push(operation == "unshift" ? [I32Const(0), LocalSet(position)] : [
					LocalGet(extra[0]),
					LocalSet(position)
				]);
			// Each inserts: a push is an insert at the end, since a store never lengthens the array (ADR 0031).
			push([
				LocalGet(array),
				LocalGet(position),
				LocalGet(valueLocal),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, "$value-array:runtime:insert-value"))
			]);
			if (result >= 0)
				push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()));
			push([Return, End]);
		}
		var current = elementType(array);
		if (operation == "push") {
			var length = allocateLocal(I32), newLength = allocateLocal(I32);
			push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
			dispatchCallsWithDefault("push", current, encodeKey, plan.usesSharedAnyStorage, Dyn, "ref", [
				{local: array, type: Array(Dyn)},
				{local: valueLocal, type: Dyn},
				{local: length, type: I32},
				{local: current, type: TypeRef}
			], Void, -1, (helper, element) -> {
				helper.appendAt(element, 0, 1, 2, 3);
				-1;
			});
			push([
				LocalGet(length),
				I32Const(1),
				I32Add,
				LocalTee(newLength),
				LocalGet(array),
				LocalGet(newLength),
				StructSet(wrapper(), WasmGcTypePlan.arrayLengthFieldIndex())
			]);
			if (result >= 0)
				body.push(LocalSet(result));
			else
				body.push(Drop);
			return;
		}
		var arguments:Array<{local:Int, type:IrType}> = [
			{local: array, type: Array(Dyn)},
			{local: valueLocal, type: Dyn},
			{local: current, type: TypeRef}
		];
		for (position in extra)
			arguments.push({local: position, type: I32});
		var newLength = allocateLocal(I32);
		dispatchCallsWithDefault(operation, current, encodeKey, plan.usesSharedAnyStorage, Dyn, "ref", arguments, I32,
			newLength, (helper, element) -> helper.insertAt(element, 0, 1, 2, operation == "unshift" ? -1 : 3));
		if (result >= 0)
			push([LocalGet(newLength), LocalSet(result)]);
	}

	/** Stores `valueLocal` after the `length` elements of `array`, in larger storage when it is full. */
	function appendAt(element:IrType, array:Int, valueLocal:Int, length:Int, typeLocal:Int):Void {
		var encoded = plan.usesSharedAnyStorage(element) ? callEncodeRef(valueLocal, typeLocal)
			: encode(element, valueLocal, typeLocal),
			capacity = allocateLocal(I32),
			storageType = plan.arrayStorageType(element),
			storage = allocateLocal(storageReference(element)),
			grown = allocateLocal(storageReference(element));
		push(loadStorage(array, element).concat([
			LocalTee(storage),
			ArrayLen,
			LocalGet(length),
			I32LeU,
			If(null),
			LocalGet(length),
			I32Const(2),
			I32Mul,
			LocalTee(capacity),
			I32Eqz,
			If(null),
			I32Const(1),
			LocalSet(capacity),
			End,
			LocalGet(capacity),
			ArrayNewDefault(storageType),
			LocalTee(grown),
			I32Const(0),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			ArrayCopy(storageType, storageType),
			LocalGet(array),
			RefCast({nullable: false, heap: Type(plan.arrayWrapperType(element))}),
			LocalGet(grown),
			StructSet(plan.arrayWrapperType(element), WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(grown),
			LocalSet(storage),
			End,
			LocalGet(storage),
			LocalGet(length),
			LocalGet(encoded),
			ArraySet(storageType)
		]));
	}

	/** Inserts `valueLocal` into `array` at the position in local `position`, or at the start for -1; the new length's local. */
	function insertAt(element:IrType, array:Int, valueLocal:Int, typeLocal:Int, position:Int):Int {
		var encoded = plan.usesSharedAnyStorage(element) ? callEncodeRef(valueLocal, typeLocal)
			: encode(element, valueLocal, typeLocal),
			oldLength = allocateLocal(I32),
			newLength = allocateLocal(I32),
			target = allocateLocal(I32),
			storageType = plan.arrayStorageType(element),
			storage = allocateLocal(storageReference(element));
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(oldLength)]));
		lower(concrete("push", element), value(I32), [
			value(Array(element)),
			value(IrTypeTools.valueType(element))
		], newLength, [
			array,
			encoded
		]);
		if (position < 0)
			push([I32Const(0), LocalSet(target)]);
		else
			push(WasmArraySemantics.clampInsertIndex(position, oldLength, target));
		push([LocalGet(target), LocalGet(oldLength), I32LtS, If(null)]);
		push(loadStorage(array, element).concat([LocalSet(storage)]));
		push([
			LocalGet(storage),
			LocalGet(target),
			I32Const(1),
			I32Add,
			LocalGet(storage),
			LocalGet(target),
			LocalGet(oldLength),
			LocalGet(target),
			I32Sub,
			ArrayCopy(storageType, storageType),
			LocalGet(storage),
			LocalGet(target),
			LocalGet(encoded),
			ArraySet(storageType),
			End
		]);
		return newLength;
	}

	/** pop and shift: box the removed element returned by the concrete operation. */
	function take(operation:String, emptyMessage:String, empty:WasmRuntimeFailure, array:Int, result:Int):Void {
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([I32Const(0), I32LeS, If(null)]));
		raiseText(emptyMessage, empty);
		body.push(End);
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var position = allocateLocal(I32),
				saved = allocateLocal(plan.valueType(Dyn));
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null)
			]);
			if (operation == "pop")
				push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([
					I32Const(1),
					I32Sub,
					LocalSet(position)
				]));
			else
				push([I32Const(0), LocalSet(position)]);
			push([
				LocalGet(array),
				LocalGet(position),
				Call(WasmModuleSupport.requiredFunctionIndex(functions, "$value-array:runtime:get")),
				LocalSet(saved),
				LocalGet(array)
			]);
			if (operation == "pop")
				push([
					LocalGet(position),
					Call(WasmModuleSupport.requiredFunctionIndex(functions,
						IrValueLaneRuntime.name(IrValueLaneRole.Resize)))
				]);
			else
				push([
					I32Const(0),
					I32Const(1),
					Call(WasmModuleSupport.requiredFunctionIndex(functions,
						IrValueLaneRuntime.name(IrValueLaneRole.Splice))),
					Drop
				]);
			push([LocalGet(saved), Return, End]);
		}
		var current = elementType(array);
		dispatchCallsWithDefault(operation, current, readGroupKey, plan.usesSharedAnyStorage, Dyn, "ref",
			[{local: array, type: Array(Dyn)}], Dyn, result, (helper, element) -> {
				if (operation == "shift") {
					var zero = helper.allocateLocal(I32);
					helper.push([I32Const(0), LocalSet(zero)]);
					var first = helper.read(element, 0, zero);
					helper.lower(concrete("remove_at", element), value(Void), [value(Array(element)), value(I32)], -1, [
						0,
						zero
					]);
					return first;
				}
				var taken = helper.allocateLocal(plan.valueType(element));
				helper.lower(concrete(operation, element), value(IrTypeTools.valueType(element)),
					[value(Array(element))],
					taken, [0]);
				return helper.box(element, taken);
			});
	}

	function removeAt(array:Int, index:Int):Void {
		emitValueArrayLaneDispatch(array, [array, index], IrValueLaneRole.RemoveAt);
		var current = elementType(array);
		dispatchCallsWithDefault("remove_at", current, storageKey, plan.usesSharedAnyStorage, Dyn, "ref",
			[{local: array, type: Array(Dyn)}, {local: index, type: I32}], Void, -1, (helper, element) -> {
				helper.lower(concrete("remove_at", element), value(Void), [value(Array(element)), value(I32)], -1, [
					0,
					1
				]);
				-1;
			});
	}

	/** Mixed storage concatenates into dynamic storage; equal storage keeps its element type. */
	function concat(left:Int, right:Int, result:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var wrapper = plan.valueArrayWrapperTypeIndex,
				total = allocateLocal(I32),
				offset = allocateLocal(I32),
				index = allocateLocal(I32),
				length = allocateLocal(I32),
				boxed = allocateLocal(plan.valueType(Dyn));
			push([
				LocalGet(left),
				RefTest({nullable: false, heap: Type(wrapper)}),
				LocalGet(right),
				RefTest({nullable: false, heap: Type(wrapper)}),
				I32Or,
				If(null),
				LocalGet(left),
				RefTest({nullable: false, heap: Type(wrapper)}),
				LocalGet(right),
				RefTest({nullable: false, heap: Type(wrapper)}),
				I32And,
				If(null)
			]);
			push([
				LocalGet(left),
				LocalGet(right),
				Call(WasmModuleSupport.requiredFunctionIndex(functions,
					IrValueLaneRuntime.storageName(IrLaneStorageOperation.Compatible)))
			]);
			push([
				If(null),
				LocalGet(left),
				LocalGet(right),
				Call(WasmModuleSupport.requiredFunctionIndex(functions,
					IrValueLaneRuntime.name(IrValueLaneRole.Concat))),
				Return,
				End,
				End
			]);
			push(loadField(left, WasmGcTypePlan.arrayLengthFieldIndex()).concat([I64ExtendI32U]));
			push(loadField(right, WasmGcTypePlan.arrayLengthFieldIndex()).concat([
				I64ExtendI32U,
				I64Add,
				I64Const(0x7fffffff),
				I64LeS,
				I32Eqz,
				If(null)
			]));
			raiseText("Array is too large", ValueArrayTooLarge);
			push([End]);
			push(loadField(left, WasmGcTypePlan.arrayLengthFieldIndex()));
			push(loadField(right, WasmGcTypePlan.arrayLengthFieldIndex()).concat([I32Add, LocalSet(total)]));
			lower("__array_alloc_ref", value(Array(Dyn)), [value(I32)], result, [total]);
			for (source in [{array: left, first: true}, {array: right, first: false}]) {
				if (source.first)
					push([I32Const(0), LocalSet(offset)]);
				push(loadField(source.array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
				forEach(index, length, () -> {
					push([
						LocalGet(source.array),
						LocalGet(index),
						Call(WasmModuleSupport.requiredFunctionIndex(functions, "$value-array:runtime:get")),
						LocalSet(boxed)
					]);
					push(loadStorage(result, Dyn));
					push([
						LocalGet(index),
						LocalGet(offset),
						I32Add,
						LocalGet(boxed),
						ArraySet(plan.arrayStorageType(Dyn))
					]);
				});
				push([LocalGet(length), LocalSet(offset)]);
			}
			push([LocalGet(result), Return, End]);
		}
		var leftType = elementType(left),
			rightType = elementType(right),
			total = allocateLocal(I32),
			offset = allocateLocal(I32),
			length = allocateLocal(I32);
		push([LocalGet(leftType), LocalGet(rightType), I32Eq, If(null)]);
		dispatchCallsWithDefault("concat", leftType, storageKey, plan.usesSharedAnyStorage, Dyn, "ref", [
			{local: left, type: Array(Dyn)},
			{local: right, type: Array(Dyn)}
		], Array(Dyn), result, (helper, element) -> {
			var joined = helper.allocateLocal(plan.valueType(Array(Dyn)));
			helper.lower(concrete("concat", element), value(Array(element)),
				[value(Array(element)), value(Array(element))], joined, [0, 1]);
			joined;
		});
		push([
			LocalGet(result),
			LocalGet(leftType),
			StructSet(wrapper(), WasmGcTypePlan.arrayElementTypeFieldIndex())
		]);
		body.push(Else);
		push(loadField(left, WasmGcTypePlan.arrayLengthFieldIndex()));
		push(loadField(right, WasmGcTypePlan.arrayLengthFieldIndex()));
		push([I32Add, LocalSet(total)]);
		lower("__array_alloc_ref", value(Array(Dyn)), [value(I32)], result, [total]);
		for (source in [
			{array: left, type: leftType, first: true},
			{array: right, type: rightType, first: false}
		]) {
			if (source.first)
				push([I32Const(0), LocalSet(offset)]);
			push(loadField(source.array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
			dispatchCallsWithDefault("box_into", source.type, readGroupKey, plan.usesSharedAnyStorage, Dyn, "ref", [
				{local: source.array, type: Array(Dyn)},
				{local: length, type: I32},
				{local: result, type: Array(Dyn)},
				{local: offset, type: I32}
			], Void, -1, (helper, element) -> {
				var index = helper.allocateLocal(I32);
				helper.forEach(index, 1, () -> {
					var boxed = helper.read(element, 0, index);
					helper.push(helper.loadStorage(2, Dyn));
					helper.push([
						LocalGet(index),
						LocalGet(3),
						I32Add,
						LocalGet(boxed),
						ArraySet(plan.arrayStorageType(Dyn))
					]);
				});
				-1;
			});
			push([LocalGet(length), LocalSet(offset)]);
		}
		body.push(End);
	}

	function reverse(array:Int):Void {
		emitValueArrayLaneDispatch(array, [array], IrValueLaneRole.Reverse);
		var current = elementType(array);
		dispatchCallsWithDefault("reverse", current, storageKey, plan.usesSharedAnyStorage, Dyn, "ref",
			[{local: array, type: Array(Dyn)}], Void, -1, (helper, element) -> {
				helper.reverseStorage(element, 0);
				-1;
			});
	}

	function reverseStorage(element:IrType, array:Int):Void {
		var storageType = plan.arrayStorageType(element),
			storage = allocateLocal(storageReference(element)),
			left = allocateLocal(I32),
			right = allocateLocal(I32),
			leftVal = allocateLocal(plan.valueType(element)),
			rightVal = allocateLocal(plan.valueType(element));
		push(loadStorage(array, element).concat([LocalSet(storage)]));
		push([I32Const(0), LocalSet(left)]);
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([
			I32Const(1),
			I32Sub,
			LocalSet(right),
			Loop(null),
			LocalGet(left),
			LocalGet(right),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(left),
			plan.arrayElementGet(element),
			LocalSet(leftVal),
			LocalGet(storage),
			LocalGet(right),
			plan.arrayElementGet(element),
			LocalSet(rightVal),
			LocalGet(storage),
			LocalGet(left),
			LocalGet(rightVal),
			ArraySet(storageType),
			LocalGet(storage),
			LocalGet(right),
			LocalGet(leftVal),
			ArraySet(storageType),
			LocalGet(left),
			I32Const(1),
			I32Add,
			LocalSet(left),
			LocalGet(right),
			I32Const(1),
			I32Sub,
			LocalSet(right),
			Br(1),
			End,
			End
		]));
	}

	/** copy, slice and splice operate on storage without converting elements. */
	function storageOperation(operation:String, lane:IrValueLaneRole, array:Int, extra:Array<Int>,
			resultType:IrType,
			result:Int):Void {
		emitValueArrayLaneDispatch(array, [array].concat(extra), lane);
		var current = elementType(array);
		var returns = !resultType.match(Void);
		dispatchCallsWithDefault(operation, current, storageKey, plan.usesSharedAnyStorage, Dyn, "ref",
			[{local: array, type: (Array(Dyn): IrType)}].concat([for (local in extra) {
				local: local,
				type: (I32: IrType)
			}]), resultType, result,
			(helper, element) -> {
				var output = returns ? helper.allocateLocal(plan.valueType(Array(Dyn))) : -1;
				helper.lower(concrete(operation, element), value(returns ? Array(element) : Void),
					[value(Array(element))].concat([for (_ in extra) value(I32)]), output,
					[for (index in 0...extra.length + 1) index]);
				output;
			});
		if (result >= 0)
			push([
				LocalGet(result),
				LocalGet(current),
				StructSet(wrapper(), WasmGcTypePlan.arrayElementTypeFieldIndex())
			]);
	}

	function resize(array:Int, length:Int):Void {
		push([LocalGet(length), I32Const(0), I32LtS, If(null)]);
		raiseText(WasmArraySemantics.MSG_NEGATIVE_RESIZE, NegativeResize);
		body.push(End);
		emitValueArrayLaneDispatch(array, [array, length], IrValueLaneRole.Resize);
		var current = elementType(array);
		dispatchCallsWithDefault("resize", current, storageKey, plan.usesSharedAnyStorage, Dyn, "ref",
			[{local: array, type: Array(Dyn)}, {local: length, type: I32}], Void, -1, (helper, element) -> {
				helper.lower(concrete("resize", element), value(Void), [value(Array(element)), value(I32)], -1, [0, 1]);
				-1;
			});
	}
}
