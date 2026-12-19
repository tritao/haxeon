package compiler.backend.wasm.gc;

import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrFunction.IrValueLaneRole;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.values.IrValueLaneRuntime;
import compiler.backend.wasm.WasmArraySemantics;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;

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
		function shared(name:String, arguments:Array<IrType>, build:WasmGcDynamicArrays->Int,
				result:IrType = Bytes):Void
			addShared(module, plan, program, representation, functions, name, arguments, build, result);
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var needsRead = false;
			for (native in operations)
				if (native.name == "__array_pop_any" || native.name == "__array_shift_any"
					|| native.name == "__array_concat_any")
					needsRead = true;
			if (needsRead)
				shared("$value-array:runtime:get", [Array(Dyn), I32], helper -> {
					var result = helper.allocateLocal(plan.valueType(Dyn));
					helper.get(0, 1, result);
					result;
				}, Dyn);
		}
		// Arrays held in storage of arrays of one element type take that type (ADR 0034): each such element type gets
		// functions that test and give it, which retype its arrays, so those are made even without a concrete view.
		var adopted:Map<Int, Bool> = [];
		for (element in ordinaryElements(plan)) {
			var nested = WasmArraySemantics.nestedElement(element, true);
			if (nested != null)
				adopted.set(plan.runtimeTypeIds.id(nested), true);
		}
		var checksCasts = Lambda.exists(operations, native -> native.name == "__array_check_cast");
		// Retyping dynamic storage converts every element, so each element type gets its own function and
		// __array_check_cast only dispatches to them; inline, its arms made one function too large to optimize.
		// Innermost element types first: retyping to an array of arrays adopts its arrays through the inner type's functions.
		var elements = ordinaryElements(plan);
		elements.sort((left, right) -> depth(left) - depth(right));
		for (element in elements) {
			var id = plan.runtimeTypeIds.id(element);
			if (id == plan.runtimeTypeIds.id(Dyn) || !checksCasts && !adopted.exists(id))
				continue;
			shared(retypeName(element, plan), [Array(Dyn), TypeRef], helper -> {
				helper.retypeTo(element, 0, 1);
				-1;
			}, Void);
			if (adopted.exists(id)) {
				shared(adoptableName(element, plan), [Array(Dyn)], helper -> helper.adoptableAs(element, 0), Bool);
				shared(adoptName(element, plan), [Array(Dyn)], helper -> {
					helper.adoptAs(element, 0);
					-1;
				}, Void);
			}
		}
		for (native in operations)
			functions.set(native.name, new WasmGcDynamicArrays(module, plan, program, representation,
				native.arguments.length, functions).emit(module, native));
	}

	/** Adds the module function `name`, whose body `build` emits into a helper of its own, unless it exists. */
	static function addShared(module:WasmModule, plan:WasmGcTypePlan, program:IrProgram,
			representation:WasmGcRepresentation, functions:Map<String, Int>, name:String, arguments:Array<IrType>,
			build:WasmGcDynamicArrays->Int, result:IrType):Int {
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
		var arguments:Array<IrType>, build:WasmGcDynamicArrays->Int;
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

	static function depth(type:IrType):Int
		return switch type {
			case Array(element): 1 + depth(element);
			default: 0;
		};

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
			accepts(element, valueLocal, ok);
			push([LocalGet(ok), LocalGet(result), I32And, LocalSet(result)]);
		});
		push([End, End]);
		return result;
	}

	/** Gives `array`, which `adoptableAs` accepted for `element`, that element type if its storage is dynamic. */
	function adoptAs(element:IrType, array:Int):Void {
		var current = elementType(array);
		push([LocalGet(current), I32Const(typeId(Dyn)), I32Eq, If(null)]);
		push([
			LocalGet(array),
			I32Const(typeId(element)),
			Call(WasmModuleSupport.requiredFunctionIndex(functions, retypeName(element, plan))),
			End
		]);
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
		// The representation keeps some locals for the whole function (array references, the required
		// length), so its locals never join the arms' shared pool.
		representation = gcRepresentation.forFunction({
			allocateLocal: newLocal,
			exceptionTag: throws ? 0 : null,
			body: null
		});
	}

	/**
	 * Locals given back by finished dispatch arms, by type. Only one arm of a dispatch runs per call and every
	 * arm sets its own scratch locals before reading them, so sibling arms can share them. Without sharing, a helper
	 * holds every arm's locals at once (tens of thousands in a large program), and optimizing engines spend
	 * memory in proportion to locals times blocks: V8 needed 5.7 GB to compile one such helper.
	 */
	final freeLocals:Map<String, Array<Int>> = [];

	/** Locals taken by the arms being emitted, innermost last; each arm returns its own when it ends. */
	final armLocals:Array<Array<{key:String, local:Int}>> = [];

	function newLocal(type:WasmValueType):Int {
		locals.push({type: type});
		return nextLocal++;
	}

	function allocateLocal(type:WasmValueType):Int {
		var key = localKey(type), free = freeLocals.get(key);
		var reused = free == null ? null : free.pop(),
			local = reused == null ? newLocal(type) : reused;
		if (armLocals.length > 0)
			armLocals[armLocals.length - 1].push({key: key, local: local});
		return local;
	}

	static function localKey(type:WasmValueType):String
		return switch type {
			case Ref(reference): (reference.nullable ? "ref null " : "ref ") + Std.string(reference.heap);
			default: Std.string(type);
		};

	function emit(module:WasmModule, native:IrNative):Int {
		var result = (switch (native.result) {
			case Void: true;
			default: false;
		}) ? -1 : allocateLocal(plan.valueType(native.result));
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)
			&& native.name != "__array_alloc_typed_ref"
			&& native.name != "__array_check_cast") {
			push(WasmGcValueArrays.resolveForward(plan, 0));
			if (native.name == "__array_concat_any")
				push(WasmGcValueArrays.resolveForward(plan, 1));
		}
		switch native.name {
			case "__array_alloc_typed_ref":
				allocTypedRef(0, 1, result);
			case "__array_check_cast":
				checkCast(0, 1, result);
			case "__array_get_any":
				get(0, 1, result);
			case "__array_set_any":
				set(0, 1, 2);
			case "__array_push_any":
				valueOperation("push", 0, [], 1, result);
			case "__array_unshift_any":
				valueOperation("unshift", 0, [], 1, result);
			case "__array_insert_any":
				valueOperation("insert", 0, [1], 2, result);
			case "__array_pop_any":
				take("pop", WasmArraySemantics.MSG_EMPTY_POP, EmptyPop, 0, result);
			case "__array_shift_any":
				take("shift", WasmArraySemantics.MSG_EMPTY_SHIFT, EmptyShift, 0, result);
			case "__array_remove_at_any":
				removeAt(0, 1);
			case "__array_concat_any":
				concat(0, 1, result);
			case "__array_copy_any":
				storageOperation("copy", IrValueLaneRole.Copy, 0, [], Array(Dyn), result);
			case "__array_slice_any":
				storageOperation("slice", IrValueLaneRole.Slice, 0, [1, 2], Array(Dyn), result);
			case "__array_splice_any":
				storageOperation("splice", IrValueLaneRole.Splice, 0, [1, 2], Array(Dyn), result);
			case "__array_reverse_any":
				reverse(0);
			case "__array_resize_any":
				resize(0, 1);
			default:
				throw new InternalError('Unknown Wasm GC dynamic array operation "${native.name}"');
		}
		if (result >= 0)
			body.push(LocalGet(result));
		body.push(Return);
		return module.addFunction(new WasmFunction(native.name, plan.wasmFunctionType(native.arguments, native.result),
			locals, body));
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

	function loadStorage(array:Int, element:IrType):Array<WasmInstruction>
		return loadField(array,
			WasmGcTypePlan.arrayDataFieldIndex()).concat([RefCast(plan.arrayStorageReference(element))]);

	function elementType(array:Int):Int {
		var local = allocateLocal(I32);
		push(loadField(array, WasmGcTypePlan.arrayElementTypeFieldIndex()));
		body.push(LocalSet(local));
		return local;
	}

	/**
	 * Branch on a runtime element type id: one arm per element type with planned storage.
	 *
	 * The arms are siblings in one block, each leaving it when it ran, not an else-if chain: a chain nests as deep
	 * as there are element types, and optimizing engines keep every local's state per open block, so a large
	 * program's dispatch (thousands of types, tens of thousands of locals) exhausted V8's memory when compiled.
	 */
	function dispatch(typeLocal:Int, arm:IrType->Void, ?except:IrType):Void {
		body.push(Block(null));
		for (element in elements) {
			if (except != null && typeId(element) == typeId(except))
				continue;
			push([LocalGet(typeLocal), I32Const(typeId(element)), I32Eq, If(null)]);
			emitArm(() -> arm(element));
			push([Br(1), End]);
		}
		// Every array is created with one of the planned storage types.
		push([Unreachable, End]);
	}

	function dispatchGrouped(typeLocal:Int, keyOf:IrType->String, arm:IrType->Void, ?except:IrType):Void {
		var groups:Array<{key:String, members:Array<IrType>}> = [];
		var byKey:Map<String, Array<IrType>> = [];
		for (element in elements) {
			if (except != null && typeId(element) == typeId(except))
				continue;
			var key = keyOf(element);
			var members = byKey.get(key);
			if (members == null) {
				members = [element];
				byKey.set(key, members);
				groups.push({key: key, members: members});
			} else {
				members.push(element);
			}
		}
		body.push(Block(null));
		for (group in groups) {
			for (i in 0...group.members.length) {
				push([LocalGet(typeLocal), I32Const(typeId(group.members[i])), I32Eq]);
				if (i > 0)
					body.push(I32Or);
			}
			body.push(If(null));
			emitArm(() -> arm(group.members[0]));
			push([Br(1), End]);
		}
		push([Unreachable, End]);
	}

	function emitArm(arm:Void->Void):Void {
		armLocals.push([]);
		arm();
		var takenLocals = armLocals.pop();
		if (takenLocals != null)
			for (taken in takenLocals) {
				var free = freeLocals.get(taken.key);
				if (free == null)
					freeLocals.set(taken.key, free = []);
				free.push(taken.local);
			}
	}

	function readGroupKey(element:IrType):String {
		return switch plan.valueType(element) {
			case Ref(_): "ref:" + plan.arrayStorageType(element);
			default: "prim:" + Std.string(element);
		};
	}

	/** Counted loop over `0 ... length`; `index` holds the position inside `each`. */
	function forEach(index:Int, length:Int, each:Void->Void):Void {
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
			argumentLocals:Array<Int>):Void
		switch representation.lowerRuntimeCall(name, output, arguments, outputLocal, argumentLocals) {
			case Handled(instructions):
				push(instructions);
			case UseDefault:
				var index = functions.get(name);
				if (index == null)
					throw new InternalError('Wasm GC dynamic array helper has no lowering or function for "$name"');
				for (local in argumentLocals)
					body.push(LocalGet(local));
				body.push(Call(index));
				if ((switch (output.type) {
					case Void: false;
					default: true;
				}))
					body.push(LocalSet(outputLocal));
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

	static inline var TYPE_NAME = "__haxeon_array_type_name";
	static inline var CAST_MESSAGE = "__haxeon_array_cast_message";

	/** Name of the element type a runtime type id denotes, from the module's shared function. */
	function typeName(typeLocal:Int):Int
		return callShared(TYPE_NAME, [typeLocal]);

	function inlineTypeName(typeLocal:Int):Int {
		var result = allocateLocal(plan.valueType(Bytes)),
			named:Array<IrType> = [I32, I64, F64, Bool, Bytes, Dyn],
			seen:Map<Int, Bool> = [for (type in named) typeId(type) => true];
		for (element in elements)
			if (!seen.exists(typeId(element))) {
				seen.set(typeId(element), true);
				named.push(element);
			}
		push(handled(representation.constantString("Object", result, [])));
		for (type in named) {
			push([LocalGet(typeLocal), I32Const(typeId(type)), I32Eq, If(null)]);
			push(handled(representation.constantString(WasmArraySemantics.staticTypeName(type), result, [])));
			body.push(End);
		}
		return result;
	}

	static inline var VALUE_TYPE_NAME = "__haxeon_value_type_name";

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
		var result = allocateLocal(plan.valueType(Bytes));
		function when(test:Array<WasmInstruction>, name:String):Void {
			push([LocalGet(valueLocal)].concat(test).concat([If(null)]));
			push(handled(representation.constantString(name, result, [])));
			body.push(End);
		}
		push(handled(representation.constantString("Object", result, [])));
		// Later matches win, so derived classes are tested after their bases.
		var live = collectLiveRuntimeTypes();
		for (object in objectsBaseFirst(live.objects, live.reflects))
			if (plan.hasObjectType(object))
				when([RefTest({nullable: false, heap: Type(plan.objectType(object))})],
					WasmModuleSupport.runtimeClassName(object));
		for (enumDecl in program.enums)
			if (plan.hasEnumType(enumDecl.name) && (live.reflects || live.enums.exists(enumDecl.name)))
				when([RefTest({nullable: false, heap: Type(plan.enumType(enumDecl.name))})], enumDecl.name);
		if (elements.length != 0)
			when([RefTest({nullable: false, heap: Type(wrapper())})], "Array");
		when([RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)})], "String");
		for (type in ([I32, Bool, I64, F64]:Array<IrType>))
			when([RefTest({nullable: false, heap: Type(plan.boxedPrimitiveType(type))})],
				WasmArraySemantics.staticTypeName(type));
		when([RefIsNull], "null");
		return result;
	}

	function collectLiveRuntimeTypes():{objects:Map<String, Bool>, enums:Map<String, Bool>, reflects:Bool} {
		var objects:Map<String, Bool> = [], enums:Map<String, Bool> = [], reflects = false;
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.NewObject, IrOpcode.ValueInit:
						switch IrTypeTools.valueType(body.valueType(body.output(row))) {
							case Obj(nameSym): var name = nameSym.name();
								objects.set(name, true);
							default:
						}
					case IrOpcode.MakeEnum:
						switch IrTypeTools.valueType(body.valueType(body.output(row))) {
							case Enum(nameSym): var name = nameSym.name();
								enums.set(name, true);
							default:
						}
					case IrOpcode.Call, IrOpcode.CNativeCall:
						var sym = body.symbol(row).name;
						if (sym == "__type_class_create" || sym == "__type_class_create_empty")
							reflects = true;
					default:
				}
		}
		return {objects: objects, enums: enums, reflects: reflects};
	}

	function objectsBaseFirst(constructed:Map<String, Bool>, reflects:Bool):Array<String> {
		var bases:Map<String, Null<String>> = [];
		for (object in program.objects)
			bases.set(object.name, object.base);
		function depthOf(name:String):Int {
			var base = bases.get(name);
			return base == null || !bases.exists(base) ? 0 : depthOf(base) + 1;
		}
		var names = [
			for (object in program.objects)
				if (!object.isValue && !WasmModuleSupport.isSyntheticRuntimeObject(object)
				&& (reflects || constructed.exists(object.name))) object.name
		];
		names.sort((left, right) -> depthOf(left) - depthOf(right));
		return names;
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
					raise(concatenate([
						literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH),
						typeName(elementType(result)),
						literal(WasmArraySemantics.MSG_ARROW),
						typeName(nestedType)
					]), ElementTypeMismatch);
					push([
						End,
						LocalGet(result),
						Call(WasmModuleSupport.requiredFunctionIndex(functions, adoptName(nested, plan)))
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
		var name = "__haxeon_array_encode_" + switch target {
			case I32: "i32";
			case I64: "i64";
			case F64: "f64";
			case F32: "f32";
			default: "other";
		};
		return addShared(module, plan, program, sharedRepresentation, functions, name, [Dyn, TypeRef], helper -> {
			var result = helper.allocateLocal(target);
			helper.push([LocalGet(0), RefIsNull, If(null)]);
			helper.push(helper.representation.zeroValue(canonical));
			helper.push([LocalSet(result), Else]);
			var opened = 0;
			for (box in ([I32, Bool, I64, F64]:Array<IrType>)) {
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

	// Natives.

	function allocTypedRef(length:Int, elementTypeLocal:Int, result:Int):Void
		dispatchGrouped(elementTypeLocal, e -> Std.string(plan.arrayStorageType(e)), element -> {
			push([
				LocalGet(length),
				LocalGet(length),
				I32Const(8),
				I32Add,
				ArrayNewDefault(plan.arrayStorageType(element)),
				LocalGet(elementTypeLocal),
				StructNew(wrapper()),
				LocalSet(result)
			]);
		});

	/** Concrete array views require exact storage; dynamic storage is retyped on the first view. */
	function checkCast(array:Int, target:Int, result:Int):Void {
		push([LocalGet(array), LocalSet(result), LocalGet(array), RefIsNull, I32Eqz, If(null)]);
		var current = elementType(array);
		push([LocalGet(current), LocalGet(target), I32Eq, I32Eqz, If(null)]);
		// A checked Dynamic target denotes an open structure, which may view closed records.
		var records = elements.filter(IrTypeTools.isRecordStorage);
		if (records.length > 0) {
			push([LocalGet(target), I32Const(typeId(Dyn)), I32Eq, If(null)]);
			for (record in records)
				push([LocalGet(current), I32Const(typeId(record)), I32Eq, If(null), LocalGet(array), Return, End]);
			body.push(End);
		}
		push([LocalGet(current), I32Const(typeId(Dyn)), I32Eq, If(null)]);
		retype(array, target);
		body.push(Else);
		raise(concatenate([
			literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH),
			typeName(current),
			literal(WasmArraySemantics.MSG_ARROW),
			typeName(target)
		]), ElementTypeMismatch);
		push([End, End, End]);
	}

	/**
	 * Give dynamic storage its first concrete element type (`hx_array_retype`). Every element
	 * is validated before the array changes, then converted into new storage of the same capacity.
	 */
	function retype(array:Int, target:Int):Void
		dispatch(target, element -> push([
			LocalGet(array),
			LocalGet(target),
			Call(WasmModuleSupport.requiredFunctionIndex(functions, retypeName(element, plan)))
		]), Dyn);

	static function retypeName(element:IrType, plan:WasmGcTypePlan):String
		return "__haxeon_array_retype_" + plan.runtimeTypeIds.id(element);

	/** Retype dynamic storage `array` to `element`, whose runtime type id `target` holds. */
	function retypeTo(element:IrType, array:Int, target:Int):Void {
		var length = allocateLocal(I32),
			index = allocateLocal(I32),
			valueLocal = allocateLocal(plan.valueType(Dyn)),
			ok = allocateLocal(I32),
			source = allocateLocal(storageReference(Dyn)),
			dynamicStorage = plan.arrayStorageType(Dyn),
			storageType = plan.arrayStorageType(element),
			converted = allocateLocal(storageReference(element));
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
		push(loadStorage(array, Dyn).concat([LocalSet(source)]));
		function eachValue(each:Void->Void):Void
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
			LocalGet(array),
			LocalGet(converted),
			StructSet(wrapper(), WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(array),
			LocalGet(target),
			StructSet(wrapper(), WasmGcTypePlan.arrayElementTypeFieldIndex())
		]);
	}

	function checkIndex(array:Int, index:Int):Void {
		push([LocalGet(index), I32Const(0), I32LtS, LocalGet(index)]);
		push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()));
		push([I32LtS, I32Eqz, I32Or, If(null)]);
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
		dispatchGrouped(current, readGroupKey,
			element -> push([LocalGet(read(element, array, index)), LocalSet(result)]));
	}

	/** Write through the storage element type, converting first; an index outside the array raises (ADR 0031). */
	function set(array:Int, index:Int, valueLocal:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var wrapper = plan.valueArrayWrapperTypeIndex,
				closure = allocateLocal(Ref({nullable: true, heap: Type(plan.closureTypeIndex)})),
				accepts = module.typeIndex(plan.wasmFunctionType([Dyn], Bool));
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(wrapper)}),
				If(null),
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
			push([
				End,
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
		dispatch(current, element -> {
			var encoded = encode(element, valueLocal, current);
			push(loadStorage(array, element).concat([
				LocalGet(index),
				LocalGet(encoded),
				ArraySet(plan.arrayStorageType(element))
			]));
		});
	}

	/** push, unshift and insert: encode for the storage, then run the concrete operation. */
	function valueOperation(operation:String, array:Int, extra:Array<Int>, valueLocal:Int, result:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			var wrapper = plan.valueArrayWrapperTypeIndex,
				closure = allocateLocal(Ref({nullable: true, heap: Type(plan.closureTypeIndex)})),
				position = allocateLocal(I32),
				accepts = module.typeIndex(plan.wasmFunctionType([Dyn], Bool));
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(wrapper)}),
				If(null),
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
			var length = allocateLocal(I32),
				capacity = allocateLocal(I32),
				newLength = allocateLocal(I32);
			push(loadField(array, WasmGcTypePlan.arrayLengthFieldIndex()).concat([LocalSet(length)]));
			dispatch(current, element -> {
				var encoded = encode(element, valueLocal, current),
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
					LocalGet(grown),
					StructSet(wrapper(), WasmGcTypePlan.arrayDataFieldIndex()),
					LocalGet(grown),
					LocalSet(storage),
					End,
					LocalGet(storage),
					LocalGet(length),
					LocalGet(encoded),
					ArraySet(storageType)
				]));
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
		dispatch(current, element -> {
			var encoded = encode(element, valueLocal, current);
			{
				var oldLength = allocateLocal(I32),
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
				if (operation == "unshift") {
					push([I32Const(0), LocalSet(target)]);
				} else {
					push([
						LocalGet(extra[0]),
						LocalSet(target),
						LocalGet(target),
						I32Const(0),
						I32LtS,
						If(null),
						LocalGet(target),
						LocalGet(oldLength),
						I32Add,
						LocalSet(target),
						End,
						LocalGet(target),
						I32Const(0),
						I32LtS,
						If(null),
						I32Const(0),
						LocalSet(target),
						End,
						LocalGet(oldLength),
						LocalGet(target),
						I32LtS,
						If(null),
						LocalGet(oldLength),
						LocalSet(target),
						End
					]);
				}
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
				if (result >= 0)
					push([LocalGet(newLength), LocalSet(result)]);
			}
		});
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
		dispatch(current, element -> {
			if (operation == "shift") {
				var zero = allocateLocal(I32);
				push([I32Const(0), LocalSet(zero)]);
				var first = read(element, array, zero);
				push([LocalGet(first), LocalSet(result)]);
				lower(concrete("remove_at", element), value(Void), [value(Array(element)), value(I32)], -1,
					[array, zero]);
			} else {
				var taken = allocateLocal(plan.valueType(element));
				lower(concrete(operation, element), value(IrTypeTools.valueType(element)), [value(Array(element))],
					taken, [array]);
				push([LocalGet(box(element, taken)), LocalSet(result)]);
			}
		});
	}

	function removeAt(array:Int, index:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions))
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null),
				LocalGet(array),
				LocalGet(index),
				Call(WasmModuleSupport.requiredFunctionIndex(functions,
					IrValueLaneRuntime.name(IrValueLaneRole.RemoveAt))),
				Return,
				End
			]);
		var current = elementType(array);
		dispatchGrouped(current, e -> Std.string(plan.arrayStorageType(e)), element -> {
			lower(concrete("remove_at", element), value(Void), [value(Array(element)), value(I32)], -1, [array, index]);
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
			index = allocateLocal(I32),
			length = allocateLocal(I32);
		push([LocalGet(leftType), LocalGet(rightType), I32Eq, If(null)]);
		dispatch(leftType, element -> {
			lower(concrete("concat", element), value(Array(element)), [value(Array(element)), value(Array(element))],
				result, [
					left,
					right
				]);
		});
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
			dispatch(source.type, element -> {
				forEach(index, length, () -> {
					var boxed = read(element, source.array, index);
					push(loadStorage(result, Dyn));
					push([
						LocalGet(index),
						LocalGet(offset),
						I32Add,
						LocalGet(boxed),
						ArraySet(plan.arrayStorageType(Dyn))
					]);
				});
			});
			push([LocalGet(length), LocalSet(offset)]);
		}
		body.push(End);
	}

	function reverse(array:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions))
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null),
				LocalGet(array),
				Call(WasmModuleSupport.requiredFunctionIndex(functions,
					IrValueLaneRuntime.name(IrValueLaneRole.Reverse))),
				Return,
				End
			]);
		var current = elementType(array);
		dispatchGrouped(current, e -> Std.string(plan.arrayStorageType(e)), element -> {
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
		});
	}

	/** copy, slice and splice operate on storage without converting elements. */
	function storageOperation(operation:String, lane:IrValueLaneRole, array:Int, extra:Array<Int>,
			resultType:IrType,
			result:Int):Void {
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions)) {
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null),
				LocalGet(array)
			]);
			for (argument in extra)
				push([LocalGet(argument)]);
			push([
				Call(WasmModuleSupport.requiredFunctionIndex(functions, IrValueLaneRuntime.name(lane))),
				Return,
				End
			]);
		}
		var current = elementType(array);
		dispatchGrouped(current, e -> Std.string(plan.arrayStorageType(e)), element -> {
			var output = (switch (resultType) {
				case Void: true;
				default: false;
			}) ? Void : Array(element);
			lower(concrete(operation, element), value(output),
				[value(Array(element))].concat([for (_ in extra) value(I32)]), result, [array].concat(extra));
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
		if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.isLinked(functions))
			push([
				LocalGet(array),
				RefTest({nullable: false, heap: Type(plan.valueArrayWrapperTypeIndex)}),
				If(null),
				LocalGet(array),
				LocalGet(length),
				Call(WasmModuleSupport.requiredFunctionIndex(functions,
					IrValueLaneRuntime.name(IrValueLaneRole.Resize))),
				Return,
				End
			]);
		var current = elementType(array);
		dispatchGrouped(current, e -> Std.string(plan.arrayStorageType(e)), element -> {
			lower(concrete("resize", element), value(Void), [value(Array(element)), value(I32)], -1, [array, length]);
		});
	}
}
