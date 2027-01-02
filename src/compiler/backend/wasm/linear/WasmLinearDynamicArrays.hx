package compiler.backend.wasm.linear;

import compiler.core.Symbol.SymbolTable;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.IrOpcode;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrFunction.IrValueLaneRole;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.passes.values.IrValueLaneRuntime;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.backend.wasm.WasmArraySemantics;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmTypeIdPlan;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmLocalRef;
import runtime.ValueText;

/**
 * Exact array storage with `Array<Dynamic>` views, ported from `native/runtime/arrays.c`.
 *
 * Every array header records its storage element type (`ARRAY_ELEMENT_TYPE_OFFSET`). Concrete
 * arrays keep unboxed storage; `Array<Dynamic>` operations read and write through the storage
 * element type, boxing on read and checking or unboxing on write. Dynamic storage takes its
 * element type on the first concrete view (`__array_check_cast`), after every element has been
 * validated, so a rejected element leaves the array untouched.
 */
class WasmLinearDynamicArrays {
	final context:WasmLinearContext;
	final module:WasmModule;
	final program:IrProgram;
	final elementTypes:Array<IrType>;
	/** The unboxed storage types this program's arrays can have, in `forStorage` order. */
	final unboxed:Array<IrType>;
	final helpers:Map<String, Int> = [];

	function new(context:WasmLinearContext) {
		this.context = context;
		module = context.module;
		program = context.program;
		elementTypes = viewedElementTypes(program, context.reachable);
		unboxed = unboxedStorage(program, context.usedNatives, context.reachable);
	}

	public static function uses(program:IrProgram, ?usedNatives:Map<String, Bool>):Bool
		return WasmArraySemantics.usesDynamicArrays(program, usedNatives);

	/** Whether any used dynamic-array operation formats runtime type names in error messages. */
	public static function usesTypeNames(program:IrProgram, ?usedNatives:Map<String, Bool>):Bool {
		for (native in program.natives) {
			if (usedNatives != null && !usedNatives.exists(native.name))
				continue;
			switch native.name {
				case "__array_set_any", "__array_push_any", "__array_unshift_any", "__array_insert_any",
					"__array_concat_any", "__array_check_cast":
					return true;
				default:
			}
		}
		return false;
	}

	/** Static strings the runtime needs for diagnostics; empty unless dynamic views are used. */
	public static function runtimeStrings(program:IrProgram, ?liveObjects:Map<String, Bool>,
			?usedNatives:Map<String, Bool>, ?reachable:SymbolMap<Bool>):Array<String> {
		if (!uses(program, usedNatives))
			return [];
		var hasGet = false,
			hasSet = false,
			hasRemoveAt = false,
			hasPop = false,
			hasShift = false,
			hasResize = false,
			hasWrite = false,
			hasInsert = false,
			hasConcat = false,
			hasCheckCast = false;
		for (native in program.natives) {
			if (usedNatives != null && !usedNatives.exists(native.name))
				continue;
			switch native.name {
				case "__array_get_any": hasGet = true;
				case "__array_set_any": hasSet = true;
					hasWrite = true;
				case "__array_remove_at_any": hasRemoveAt = true;
				case "__array_pop_any": hasPop = true;
				case "__array_shift_any": hasShift = true;
				case "__array_resize_any": hasResize = true;
				case "__array_push_any", "__array_unshift_any": hasWrite = true;
				case "__array_insert_any": hasInsert = true;
					hasWrite = true;
				case "__array_concat_any": hasConcat = true;
				case "__array_check_cast": hasCheckCast = true;
				default:
			}
		}
		var result:Array<String> = [];
		if (hasGet || hasSet || hasRemoveAt || hasInsert)
			result.push(WasmArraySemantics.MSG_INDEX_OUT_OF_BOUNDS);
		if (hasPop)
			result.push(WasmArraySemantics.MSG_EMPTY_POP);
		if (hasShift)
			result.push(WasmArraySemantics.MSG_EMPTY_SHIFT);
		if (hasResize)
			result.push(WasmArraySemantics.MSG_NEGATIVE_RESIZE);
		if (hasWrite) {
			result.push(WasmArraySemantics.MSG_CANT_CAST);
			result.push(WasmArraySemantics.MSG_TO);
			result.push("null");
			result.push("Object");
			if (WasmLinearValueArrays.uses(program, usedNatives))
				result.push(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH);
		}
		if (hasConcat) {
			result.push(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH);
			result.push(WasmArraySemantics.MSG_ARROW);
			result.push("Object");
		}
		if (hasCheckCast) {
			result.push(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH);
			result.push(WasmArraySemantics.MSG_ARROW);
			result.push("Dynamic");
			result.push(WasmArraySemantics.MSG_ELEMENT_PREFIX);
			result.push(WasmArraySemantics.MSG_IS);
			result.push(WasmArraySemantics.MSG_CLOSE_PAREN);
			result.push("null");
			result.push("Object");
		}
		return result;
	}

	/** Places the sorted sparse `(typeId, stringPoolId)` table for non-class types used by `__haxeon_array_type_name`. */
	public static function placeSparseTypeNameTable(module:WasmModule, program:IrProgram,
			pool:compiler.backend.wasm.WasmStringPool, start:Int, ?liveObjects:Map<String, Bool>,
			?usedNatives:Map<String, Bool>, ?reachable:SymbolMap<Bool>):{
				address:Int,
				count:Int,
				end:Int
			} {
		if (!usesTypeNames(program, usedNatives))
			return {address: 0, count: 0, end: start};
		var plan = module.runtimeTypeIds,
			denseCount = plan == null ? 0 : plan.classHashes.length,
			objectNames:Map<String, Bool> = [
				for (object in program.objects)
					if (!WasmModuleSupport.isSyntheticRuntimeObject(object)
					&& (liveObjects == null || liveObjects.exists(object.name)))
					object.name => true
			],
			entries:Array<{id:Int, nameId:Int}> = [],
			seen:Map<Int, Bool> = [];
		function add(type:IrType, name:String):Void {
			var id = module.runtimeTypeId(type),
				classIndex = id - WasmTypeIdPlan.CLASS_BASE,
				inClassTable = classIndex >= 0 && classIndex < denseCount && (switch type {
					case Obj(objectNameSym): var objectName = objectNameSym.name();
						objectNames.exists(objectName);
					default: false;
				});
			if (inClassTable)
				return;
			if (seen.exists(id))
				return;
			seen.set(id, true);
			entries.push({id: id, nameId: pool.intern(name)});
		}
		var core:Array<IrType> = WasmArraySemantics.CORE_NAMED_TYPES.concat([Array(Dyn)]);
		for (type in core.concat(WasmNumberBoxes.WIDTHS))
			add(type, WasmArraySemantics.staticTypeName(type));
		for (object in program.objects)
			if (!WasmModuleSupport.isSyntheticRuntimeObject(object)
				&& (liveObjects == null || liveObjects.exists(object.name)))
				add(Obj(SymbolTable.intern(object.name)), WasmModuleSupport.runtimeClassName(object.name));
		for (enumDecl in program.enums)
			add(Enum(SymbolTable.intern(enumDecl.name)), enumDecl.name);
		for (type in viewedElementTypes(program, reachable))
			add(type, WasmArraySemantics.staticTypeName(type));
		if (entries.length == 0)
			return {address: 0, count: 0, end: start};
		entries.sort((a, b) -> a.id < b.id ? -1 : (a.id > b.id ? 1 : 0));
		var address = WasmModuleSupport.align(start, 4),
			bytes = std.bytes.Bytes.alloc(entries.length * 8);
		for (i in 0...entries.length) {
			var at = i * 8;
			bytes.setInt32(at, entries[i].id);
			bytes.setInt32(at + 4, entries[i].nameId);
		}
		module.data.push({offset: address, bytes: bytes, censusCategory: "array type names"});
		return {address: address, count: entries.length, end: address + entries.length * 8};
	}

	/** The dynamic-view operation `name`, or null when it is not one (WasmLinearRuntime.define). */
	public static function define(context:WasmLinearContext, name:String):Null<Int> {
		if (!WasmArraySemantics.isDynamicOperation(name))
			return null;
		if (context.dynamicArrays == null)
			context.dynamicArrays = new WasmLinearDynamicArrays(context);
		return context.dynamicArrays.emit(name);
	}

	/**
	 * Int, Float and Int64 storage, which every program can have, then each other unboxed storage type the program
	 * allocates an array of: a dynamic view dispatches only on kinds that can exist.
	 */
	static function unboxedStorage(program:IrProgram, ?usedNatives:Map<String, Bool>,
			?reachable:SymbolMap<Bool>):Array<IrType> {
		var used:Map<String, Bool> = [];
		for (native in program.natives) {
			if (usedNatives != null && !usedNatives.exists(native.name))
				continue;
			var parts = IrArrayNatives.parse(native.name);
			if (parts != null)
				used.set(IrTypeIdentity.text(parts.element), true);
		}
		if (reachable != null) {
			for (fn in program.functions) {
				if (!reachable.exists(fn.symbol.symbolId()))
					continue;
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.NewArray:
							switch body.valueType(body.output(row)) {
								case Array(Bool): used.set(IrTypeIdentity.text(I32), true);
								case Array(elem): used.set(IrTypeIdentity.text(elem), true);
								default:
							}
						case IrOpcode.ArrayGet | IrOpcode.ArraySet:
							if (body.operandCount(row) > 0)
								switch body.valueType(body.operand(row, 0)) {
									case Array(Bool): used.set(IrTypeIdentity.text(I32), true);
									case Array(elem): used.set(IrTypeIdentity.text(elem), true);
									default:
								}
						default:
					}
			}
		}
		return ([I32, F64, I64, F32, I8, U8, I16, U16, U32, U64]:Array<IrType>).filter(type -> reachable != null
			? used.exists(IrTypeIdentity.text(type)) : switch type {
				case I32, F64, I64: true;
				default: used.exists(IrTypeIdentity.text(type));
			});
	}

	/** The value a dynamic value encodes as for storage `stored`: Float32 narrows the Float it gets. */
	static function encodedKind(stored:IrType):WasmValueType
		return switch stored {
			case F64, F32: F64;
			case I64, U64: I64;
			default: I32;
		};

	/** Element types that `__array_check_cast` and typed reference allocation receive as type values. */
	public static function viewedElementTypes(program:IrProgram, ?reachable:SymbolMap<Bool>):Array<IrType> {
		var result:Array<IrType> = [], seen:Map<String, Bool> = [];
		for (fn in program.functions) {
			if (reachable != null && !reachable.exists(fn.symbol.symbolId()))
				continue;
			var body = fn.encodedBody(), typeValues:Map<Int, IrType> = [];
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.TypeValue)
					typeValues.set(body.output(row), body.typeOperand(row));
			for (row in body.rows()) {
				var type:Null<IrType> = null;
				if (body.opcode(row) == IrOpcode.NewArray) {
					switch body.valueType(body.output(row)) {
						case Array(element) if (!IrTypeTools.isDynamic(element) && !element.match(Structure(_))
							&& IrArrayNatives.kindOf(element) == "ref"):
							type = element;
						default:
					}
				} else if (body.operandCount(row) == 2) {
					// An instance holds the element types of its erased arrays, which a store by name checks (`IrObjectReflection`).
					var receives = switch body.opcode(row) {
						case IrOpcode.Call: switch body.symbol(row).name {
								case "__array_check_cast", "__array_alloc_typed_ref": true;
								default: false;
							}
						case IrOpcode.FieldSet: true;
						default: false;
					};
					if (receives)
						type = typeValues.get(body.operand(row, 1));
				}
				// Storage of arrays of arrays adopts the arrays it holds (`nestedElement`), so their element types are viewed too.
				while (type != null && !seen.exists(IrTypeIdentity.text(type))) {
					seen.set(IrTypeIdentity.text(type), true);
					result.push(type);
					type = WasmArraySemantics.nestedElement(type);
				}
			}
		}
		return result;
	}

	inline function typeId(type:IrType):Int
		return module.runtimeTypeId(type);

	function string(value:String):Int {
		var offset = context.strings.get(value);
		if (offset == null)
			throw new InternalError('Linear Wasm dynamic array runtime string "$value" was not registered');
		return offset;
	}

	function concrete(name:String):Int
		return context.runtimeFunction(name);

	function helper(name:String, create:(String) -> Int):Int {
		var index = helpers.get(name);
		if (index == null) {
			index = create(name);
			helpers.set(name, index);
		}
		return index;
	}

	/** The nested array types among the viewed element types, with their element. */
	function nestedTypes():Array<{array:IrType, element:IrType}>
		return WasmArraySemantics.nestedArrayTypes(elementTypes);

	/** Like `helper`, for a helper that may call itself through others: its index is known before its body is built. */
	function recursiveHelper(name:String, type:WasmFunctionType, build:(WasmFunctionBuilder) -> Void):Int {
		var index = helpers.get(name);
		if (index == null) {
			var builder = new WasmFunctionBuilder(name, type);
			index = builder.register(module);
			helpers.set(name, index);
			build(builder);
			module.setFunction(index, builder.finish());
		}
		return index;
	}

	/**
	 * Whether `array` has storage of the element type `target`, or dynamic storage whose every element it accepts
	 * (`hx_array_adoptable`).
	 */
	function adoptable():Int
		return recursiveHelper("__haxeon_array_adoptable", {parameters: [I32, I32], results: [I32]}, builder -> {
			var array = builder.parameter("array", 0),
				target = builder.parameter("target", 1),
				elementType = builder.local("elementType", I32),
				length = builder.local("length", I32),
				index = builder.local("index", I32),
				source = builder.local("source", I32),
				check = accepts();
			loadElementType(builder, array);
			builder.localTee(elementType);
			builder.localGet(target);
			builder.emit(I32Eq);
			builder.if_(builder -> {
				builder.i32Const(1);
				builder.return_();
			});
			isOneOf(builder, elementType, [Dyn]);
			builder.i32Eqz();
			builder.if_(builder -> {
				builder.i32Const(0);
				builder.return_();
			});
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
			builder.localSet(length);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localSet(source);
			builder.emitAll(WasmArraySemantics.countedLoop(index, [LocalGet(length)], [
				LocalGet(target),
				LocalGet(source),
				LocalGet(index),
				I32Const(4),
				I32Mul,
				I32Add,
				I32Load(0),
				Call(check),
				I32Eqz,
				If(null),
				I32Const(0),
				Return,
				End
			]));
			builder.i32Const(1);
			builder.return_();
		});

	/** Gives `array`, which `adoptable` accepted for `target`, that element type if its storage is dynamic. */
	function adopt():Int
		return recursiveHelper("__haxeon_array_adopt", {parameters: [I32, I32], results: []}, builder -> {
			var array = builder.parameter("array", 0),
				target = builder.parameter("target", 1),
				elementType = builder.local("elementType", I32);
			builder.localGet(array);
			builder.i32Eqz();
			builder.if_(builder -> builder.return_());
			loadElementType(builder, array);
			builder.localTee(elementType);
			builder.localGet(target);
			builder.emit(I32Eq);
			isOneOf(builder, target, [Dyn]);
			builder.emit(I32Or);
			builder.if_(builder -> builder.return_());
			builder.localGet(array);
			builder.localGet(target);
			builder.call(builder.functionRef(retype()));
		});

	/** For storage of a nested array type in `elementType`, adopts `value` for the element type that storage records. */
	function adoptNested(builder:WasmFunctionBuilder, elementType:WasmLocalRef, value:WasmLocalRef):Void
		for (nested in nestedTypes()) {
			isOneOf(builder, elementType, [nested.array]);
			builder.if_(builder -> {
				builder.localGet(value);
				builder.i32Const(typeId(nested.element));
				builder.call(builder.functionRef(adopt()));
			});
		}

	function emit(name:String):Int {
		var valueOp = WasmArraySemantics.valueOperationSpec(name);
		if (valueOp != null)
			return addValueOperation(name, valueOp.operation, valueOp.positioned);
		var takeOp = WasmArraySemantics.takeOperationSpec(name);
		if (takeOp != null)
			return addTake(name, takeOp.operation, takeOp.first, takeOp.emptyMessage, takeOp.emptyFailure);
		var storageOp = WasmArraySemantics.storageOperationSpec(name);
		if (storageOp != null)
			return addStorageOperation(name, storageOp.operation, storageOp.lane,
				[for (_ in 0...(1 + storageOp.extraArgCount)) I32], [I32]);
		return switch name {
			case "__array_alloc_typed_ref": addAllocTypedRef(name);
			case "__array_check_cast": addCheckCast(name);
			case "__array_get_any": addGet(name);
			case "__array_set_any": addSet(name);
			case "__array_remove_at_any": addRemoveAt(name);
			case "__array_concat_any": addConcat(name);
			case "__array_reverse_any": addReverse(name);
			case "__array_resize_any": addResize(name);
			default: throw new InternalError('Unknown dynamic array operation "$name"');
		};
	}

	// Shared emission helpers.

	static function loadElementType(builder:WasmFunctionBuilder, array:WasmLocalRef):Void {
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
	}

	/**
	 * Push whether the box type id in `local` is one of `types`: a number type stands for its family's boxes, a width's box
	 * read as its family's (WasmNumberBoxes).
	 */
	function boxIsOneOf(builder:WasmFunctionBuilder, local:WasmLocalRef, types:Array<IrType>):Void
		isOneOf(builder, local, [for (type in types) for (member in WasmNumberBoxes.members(type)) member]);

	/** Push `local == typeId(type)` for each listed type, or-ed together. */
	function isOneOf(builder:WasmFunctionBuilder, local:WasmLocalRef, types:Array<IrType>):Void {
		for (index in 0...types.length) {
			builder.localGet(local);
			builder.i32Const(typeId(types[index]));
			builder.emit(I32Eq);
			if (index > 0)
				builder.emit(I32Or);
		}
	}

	/**
	 * Dispatch on the storage element type: `body` runs with each unboxed storage type the program has (Bool with Int's),
	 * and last with Dyn for reference storage.
	 */
	function forStorage(builder:WasmFunctionBuilder, elementType:WasmLocalRef,
			body:(WasmFunctionBuilder, IrType) -> Void, ?result:WasmValueType):Void {
		function from(builder:WasmFunctionBuilder, index:Int):Void {
			if (index == unboxed.length) {
				body(builder, Dyn);
				return;
			}
			var stored = unboxed[index];
			isOneOf(builder, elementType, stored.match(I32) ? [I32, Bool] : [stored]);
			builder.ifElse(builder -> body(builder, stored), builder -> from(builder, index + 1), result);
		}
		from(builder, 0);
	}

	/** The unboxed storage types whose elements take `width` bytes. */
	function ofWidth(width:Int):Array<IrType>
		return unboxed.filter(stored -> WasmLayout.arrayStride(stored) == width);

	/** Address of element `index` given its stride local. */
	static function slotAddress(builder:WasmFunctionBuilder, array:WasmLocalRef, index:WasmLocalRef,
			stride:WasmLocalRef):Void {
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
		builder.localGet(index);
		builder.localGet(stride);
		builder.emit(I32Mul);
		builder.i32Add();
	}

	/** Concatenate strings produced by each part; the result is left on the stack. */
	function concatenate(builder:WasmFunctionBuilder, parts:Array<(WasmFunctionBuilder) -> Void>):Void {
		var concat = stringConcat();
		parts[0](builder);
		for (index in 1...parts.length) {
			parts[index](builder);
			builder.call(builder.functionRef(concat));
		}
	}

	function literal(value:String):(WasmFunctionBuilder) -> Void {
		var offset = string(value);
		return builder -> builder.i32Const(offset);
	}

	function typeNameOf(local:WasmLocalRef):(WasmFunctionBuilder) -> Void {
		var name = typeName();
		return builder -> {
			builder.localGet(local);
			builder.call(builder.functionRef(name));
		};
	}

	function valueTypeNameOf(local:WasmLocalRef):(WasmFunctionBuilder) -> Void {
		var name = valueTypeName();
		return builder -> {
			builder.localGet(local);
			builder.call(builder.functionRef(name));
		};
	}

	/** Raises `failure` with the message on the stack (ADR 0033); the enclosing path is unreachable afterwards. */
	function raise(builder:WasmFunctionBuilder, failure:WasmRuntimeFailure):Void {
		builder.i32Const(failure.kind());
		builder.call(builder.functionRef(fail()));
		builder.emit(Unreachable);
	}

	/** Raise "Array element type mismatch: <from> -> <to>". */
	function raiseMismatch(builder:WasmFunctionBuilder, fromType:WasmLocalRef, toType:WasmLocalRef):Void {
		concatenate(builder, [
			literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH),
			typeNameOf(fromType),
			literal(WasmArraySemantics.MSG_ARROW),
			typeNameOf(toType)
		]);
		raise(builder, ElementTypeMismatch);
	}

	/** Call the static closure stored at `bridgeOffset` in value-array header `array` (operands already on stack). */
	function emitValueArrayBridgeCall(builder:WasmFunctionBuilder, array:WasmLocalRef, bridgeOffset:Int,
			signature:WasmFunctionType):Void
		builder.emitAll([
			LocalGet(array),
			I32Load(bridgeOffset),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			CallIndirect(module.typeIndex(signature))
		]);

	/** Resolve forwarding on `array` and if it is a value array, run `body` and return. */
	function emitValueArrayGuard(builder:WasmFunctionBuilder, array:WasmLocalRef,
			body:(WasmFunctionBuilder) -> Void):Void {
		builder.emitAll(WasmLinearValueArrays.resolveForward(array));
		builder.emitAll([
			LocalGet(array),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq,
			If(null)
		]);
		body(builder);
		builder.emitAll([Return, End]);
	}

	/** Validate `value` against `array`'s value-array accepts bridge, raising `ElementTypeMismatch` on failure. */
	function emitValueArrayAcceptsCheck(builder:WasmFunctionBuilder, array:WasmLocalRef, value:WasmLocalRef):Void {
		builder.localGet(value);
		emitValueArrayBridgeCall(builder, array, WasmLayout.VALUE_ARRAY_ACCEPTS_BRIDGE_OFFSET,
			{parameters: [I32], results: [I32]});
		builder.emitAll([I32Eqz, If(null)]);
		builder.i32Const(string(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH));
		raise(builder, ElementTypeMismatch);
		builder.emit(End);
	}

	/** Dispatch directly to `lane` when `array` is a value array and `lane` is linked. */
	function emitValueArrayLaneDispatch(builder:WasmFunctionBuilder, array:WasmLocalRef, args:Array<WasmLocalRef>,
			lane:IrValueLaneRole, resolve:Bool = true):Void {
		var laneName = IrValueLaneRuntime.name(lane);
		if (!context.functions.exists(laneName))
			return;
		if (resolve)
			builder.emitAll(WasmLinearValueArrays.resolveForward(array));
		builder.emitAll([
			LocalGet(array),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq,
			If(null)
		]);
		for (arg in args)
			builder.localGet(arg);
		builder.emitAll([Call(concrete(laneName)), Return, End]);
	}

	// Runtime helper functions.

	function stringConcat():Int
		return context.runtimeFunction("__string_concat");

	function typeTest():Int
		return context.runtimeFunction("__std_is_of_type");

	function intToString():Null<Int>
		return context.functions.get(StdlibNames.WASM_STRINGS_INT_TO_STRING);

	/** Calls `std.RuntimeError.raise` with a message and a failure's kind, or traps when the program cannot throw. */
	function fail():Int
		return helper("__haxeon_array_fail", name -> {
			var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: []}),
				raise = context.functions.get(StdlibNames.RUNTIME_ERROR_RAISE);
			if (raise != null)
				builder.emitAll([LocalGet(1), LocalGet(0), Call(raise)]);
			else
				builder.emit(Unreachable);
			return module.addFunction(builder.finish());
		});

	function typeName():Int
		return helper(WasmArraySemantics.TYPE_NAME_HELPER, name -> {
			var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
				id = builder.parameter("typeId", 0),
				low = builder.local("low", I32),
				high = builder.local("high", I32),
				mid = builder.local("mid", I32),
				row = builder.local("row", I32),
				key = builder.local("key", I32);
			WasmLinearTables.emitDenseClassLookup(builder, id, context.classNameTable, context.classNameCount, key,
				found -> {
					builder.localGet(found);
					builder.i32Const(1);
					builder.emit(I32Sub);
					builder.call(builder.functionRef(context.stringPoolFn));
					builder.return_();
				});
			WasmLinearTables.emitSortedPairLookup(builder, id, context.arrayTypeNameSparseTable,
				context.arrayTypeNameSparseCount, low, high, mid, row, key, foundRow -> {
					builder.localGet(foundRow);
					builder.emit(I32Load(4));
					builder.call(builder.functionRef(context.stringPoolFn));
					builder.return_();
				});
			builder.i32Const(string("Object"));
			builder.return_();
			return module.addFunction(builder.finish());
		});

	function valueTypeName():Int
		return helper("__haxeon_array_value_type_name", name -> {
			var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
				value = builder.parameter("value", 0),
				names = typeName();
			builder.localGet(value);
			builder.i32Eqz();
			builder.if_(builder -> {
				builder.i32Const(string("null"));
				builder.return_();
			});
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.call(builder.functionRef(names));
			builder.return_();
			return module.addFunction(builder.finish());
		});

	/** Storage stride: each unboxed storage type's width, four bytes for references. */
	function stride():Int
		return helper("__haxeon_array_stride", name -> {
			var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
				array = builder.parameter("array", 0),
				elementType = builder.local("elementType", I32);
			loadElementType(builder, array);
			builder.localSet(elementType);
			for (width in [8, 2, 1]) {
				var types = ofWidth(width);
				if (types.length == 0)
					continue;
				isOneOf(builder, elementType, types);
				builder.if_(builder -> {
					builder.i32Const(width);
					builder.return_();
				});
			}
			builder.i32Const(4);
			builder.return_();
			return module.addFunction(builder.finish());
		});

	/** Read element `index` as a dynamic value, boxing primitive storage (`hx_any_read`). */
	function box():Int
		return helper("__haxeon_array_box", name -> {
			var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
				array = builder.parameter("array", 0),
				index = builder.parameter("index", 1),
				elementType = builder.local("elementType", I32),
				boxed = builder.local("boxed", I32),
				allocator = context.allocatorFunction;
			if (context.functions.exists(IrValueLaneRuntime.storageName(IrLaneStorageOperation.ReadValidity)))
				emitValueArrayGuard(builder, array, builder -> {
					builder.emitAll([
						LocalGet(array),
						LocalGet(index),
						Call(concrete(IrValueLaneRuntime.storageName(IrLaneStorageOperation.ReadValidity))),
						I32Eqz,
						If(null),
						I32Const(0),
						Return,
						End,
						LocalGet(array),
						LocalGet(index)
					]);
					emitValueArrayBridgeCall(builder, array, WasmLayout.VALUE_ARRAY_READ_BRIDGE_OFFSET,
						{parameters: [I32, I32], results: [I32]});
				});
			loadElementType(builder, array);
			builder.localSet(elementType);
			forStorage(builder, elementType, (builder, stored) -> {
				if (stored.match(Dyn)) {
					builder.localGet(array);
					builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
					builder.localGet(index);
					builder.i32Const(4);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.emit(I32Load(0));
					builder.localSet(boxed);
					return;
				}
				// An element boxes at its width (ADR 0024 decision 5), in its family's layout (WasmNumberBoxes).
				var family = WasmNumberBoxes.family(stored),
					payload = encodedKind(family == null ? stored : family);
				builder.i32Const(switch payload {
					case F64: WasmLayout.DYN_F64_SIZE;
					case I64: WasmLayout.DYN_I64_SIZE;
					default: WasmLayout.DYN_I32_SIZE;
				});
				builder.call(builder.functionRef(allocator));
				builder.localTee(boxed);
				// Int storage boxes as its own type, Int or Bool.
				if (stored.match(I32))
					builder.localGet(elementType);
				else
					builder.i32Const(module.runtimeTypeId(stored));
				builder.emit(I32Store(0));
				builder.localGet(boxed);
				builder.localGet(array);
				builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
				builder.localGet(index);
				builder.i32Const(WasmLayout.arrayStride(stored));
				builder.emit(I32Mul);
				builder.i32Add();
				builder.emit(WasmLinearArrays.arrayLoad(stored, 0));
				switch stored {
					case F32: builder.emit(F64PromoteF32);
					case U32: builder.emit(I64ExtendI32U);
					default:
				}
				builder.emit(switch payload {
					case F64: F64Store(WasmLayout.DYN_PAYLOAD_OFFSET);
					case I64: I64Store(WasmLayout.DYN_PAYLOAD_OFFSET);
					default: I32Store(WasmLayout.DYN_PAYLOAD_OFFSET);
				});
			});
			builder.localGet(boxed);
			builder.return_();
			return module.addFunction(builder.finish());
		});

	/**
	 * True when a dynamic value converts to the element type without changing its meaning
	 * (`hx_array_accepts`): Int storage never truncates a Float, only Bool fills Bool storage,
	 * and class, enum and array storage require a matching runtime type.
	 */
	function accepts():Int
		return recursiveHelper("__haxeon_array_accepts", {parameters: [I32, I32], results: [I32]}, builder -> {
			var target = builder.parameter("target", 0),
				value = builder.parameter("value", 1),
				valueType = builder.local("valueType", I32),
				test = typeTest();
			function when(types:Array<IrType>, body:(WasmFunctionBuilder) -> Void):Void {
				if (types.length == 0)
					return;
				isOneOf(builder, target, types);
				builder.if_(body);
			}
			function returnNullOr(builder:WasmFunctionBuilder, check:(WasmFunctionBuilder) -> Void):Void {
				builder.localGet(value);
				builder.i32Eqz();
				builder.if_(builder -> {
					builder.i32Const(1);
					builder.return_();
				});
				check(builder);
				builder.return_();
			}
			builder.localGet(value);
			builder.i32Eqz();
			builder.ifElse(builder -> builder.i32Const(0), builder -> {
				builder.localGet(value);
				builder.emit(I32Load(0));
			}, I32);
			builder.localSet(valueType);
			when(unboxed.filter(stored -> !WasmArraySemantics.isFloatStorage(stored)), builder -> {
				boxIsOneOf(builder, valueType, WasmArraySemantics.acceptedPrimitiveBoxes(I32));
				builder.return_();
			});
			when(unboxed.filter(WasmArraySemantics.isFloatStorage), builder -> {
				boxIsOneOf(builder, valueType, WasmArraySemantics.acceptedPrimitiveBoxes(F64));
				builder.return_();
			});
			when([Bool], builder -> {
				boxIsOneOf(builder, valueType, WasmArraySemantics.acceptedPrimitiveBoxes(Bool));
				builder.return_();
			});
			when([Bytes],
				builder -> returnNullOr(builder, builder -> boxIsOneOf(builder, valueType, [Bytes])));
			for (type in elementTypes)
				switch type {
					case Obj(_) | Virtual(_) if (nominal(type)):
						when([type], builder -> returnNullOr(builder, builder -> {
							builder.localGet(value);
							builder.localGet(target);
							builder.call(builder.functionRef(test));
						}));
					case Enum(_):
						when([type], builder -> returnNullOr(builder,
							builder -> boxIsOneOf(builder, valueType, [type])));
					case Array(_):
						when([type], builder -> returnNullOr(builder, builder -> {
							boxIsOneOf(builder, valueType, [Array(Dyn)]);
							var nested = WasmArraySemantics.nestedElement(type);
							if (nested != null) {
								var nestedType:IrType = nested;
								// An array held where arrays of `nested` are stored must have, or be able to take, that storage.
								builder.ifElse(builder -> {
									builder.localGet(value);
									builder.i32Const(typeId(nestedType));
									builder.call(builder.functionRef(adoptable()));
								}, builder -> builder.i32Const(0), I32);
							}
						}));
					default:
				}
			// Dynamic, structural and function storage converts through the ordinary dynamic cast.
			builder.i32Const(1);
			builder.return_();
		});

	/** Classes and interfaces carry a runtime type test; structural types convert unchecked. */
	function nominal(type:IrType):Bool
		return switch type {
			case Obj(_): true;
			case Virtual(nameSym): var name = nameSym.name();
				program.interfaces.any(candidate -> candidate.name == name);
			default: false;
		};

	/** Raise "Can't cast <value> to <element>" for a value that storage cannot hold. */
	function raiseCast(builder:WasmFunctionBuilder, value:WasmLocalRef, elementType:WasmLocalRef):Void {
		concatenate(builder, [
			literal(WasmArraySemantics.MSG_CANT_CAST),
			valueTypeNameOf(value),
			literal(WasmArraySemantics.MSG_TO),
			typeNameOf(elementType)
		]);
		raise(builder, InvalidCast);
	}

	/**
	 * Convert a dynamic value for storage of the array's element type (`hx_any_encode`):
	 * primitive storage unboxes numbers as a dynamic cast would, reference storage checks the value.
	 */
	function encode(kind:WasmValueType, reference:Bool):Int
		return helper(WasmArraySemantics.encodeHelperName(kind, reference), name -> {
			var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [kind]}),
				array = builder.parameter("array", 0),
				value = builder.parameter("value", 1),
				elementType = builder.local("elementType", I32),
				valueType = builder.local("valueType", I32);
			loadElementType(builder, array);
			builder.localSet(elementType);
			if (reference) {
				var check = accepts(),
					valueElementType = builder.local("valueElementType", I32),
					nestedType = builder.local("nestedType", I32);
				// An array of another element type stored where arrays of one are: the mismatch a concrete view reports.
				for (nested in nestedTypes()) {
					isOneOf(builder, elementType, [nested.array]);
					builder.if_(builder -> {
						builder.localGet(value);
						builder.if_(builder -> {
							builder.localGet(value);
							builder.emit(I32Load(0));
							builder.localSet(valueType);
							boxIsOneOf(builder, valueType, [Array(Dyn)]);
							builder.if_(builder -> {
								builder.localGet(value);
								builder.i32Const(typeId(nested.element));
								builder.call(builder.functionRef(adoptable()));
								builder.i32Eqz();
								builder.if_(builder -> {
									loadElementType(builder, value);
									builder.localSet(valueElementType);
									builder.i32Const(typeId(nested.element));
									builder.localSet(nestedType);
									raiseMismatch(builder, valueElementType, nestedType);
								});
							});
						});
					});
				}
				isOneOf(builder, elementType, [Dyn]);
				builder.localGet(elementType);
				builder.localGet(value);
				builder.call(builder.functionRef(check));
				builder.emit(I32Or);
				builder.if_(builder -> {
					adoptNested(builder, elementType, value);
					builder.localGet(value);
					builder.return_();
				});
				raiseCast(builder, value, elementType);
				return module.addFunction(builder.finish());
			}
			builder.localGet(value);
			builder.i32Eqz();
			builder.if_(builder -> {
				builder.emit((switch (kind) {
					case F64: true;
					default: false;
				}) ? F64Const(0.0) : (switch (kind) {
					case I64: true;
					default: false;
				}) ? I64Const(0) : I32Const(0));
				builder.return_();
			});
			builder.localGet(value);
			builder.emit(I32Load(0));
			builder.localSet(valueType);
			function from(types:Array<IrType>, convert:(WasmFunctionBuilder) -> Void):Void {
				boxIsOneOf(builder, valueType, types);
				builder.if_(builder -> {
					builder.localGet(value);
					convert(builder);
					builder.return_();
				});
			}
			switch kind {
				case F64:
					from([I32, Bool], builder -> {
						builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(F64ConvertI32S);
					});
					from([F64], builder -> builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET)));
					from([I64], builder -> {
						builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(F64ConvertI64S);
					});
				case I64:
					from([I32, Bool], builder -> {
						builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(I64ExtendI32S);
					});
					from([I64], builder -> builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET)));
					from([F64], builder -> {
						builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(I64FromF64);
					});
				default:
					// Bool storage keeps HashLink's normalized truth value.
					from([I32, Bool], builder -> {
						builder.emit(I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.localSet(valueType);
						isOneOf(builder, elementType, [Bool]);
						builder.ifElse(builder -> {
							builder.localGet(valueType);
							builder.i32Eqz();
							builder.i32Eqz();
						}, builder -> builder.localGet(valueType), I32);
					});
					from([F64], builder -> {
						builder.emit(F64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(I32FromF64);
					});
					from([I64], builder -> {
						builder.emit(I64Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emit(I32WrapI64);
					});
			}
			raiseCast(builder, value, elementType);
			return module.addFunction(builder.finish());
		});

	/** Push the encoded value for the storage kind selected by `forStorage`. */
	function pushEncoded(builder:WasmFunctionBuilder, kind:WasmValueType, reference:Bool, array:WasmLocalRef,
			value:WasmLocalRef):Void {
		builder.localGet(array);
		builder.localGet(value);
		builder.call(builder.functionRef(encode(kind, reference)));
	}

	/** Dispatch a call to the concrete operation for the array's storage, passing its encoded value. */
	function dispatchEncoded(builder:WasmFunctionBuilder, operation:String, array:WasmLocalRef,
			before:Array<WasmLocalRef>, value:WasmLocalRef,
			elementType:WasmLocalRef, ?result:WasmValueType):Void {
		var encodedLocals:Map<String, WasmLocalRef> = [];
		function encodedLocal(valueType:WasmValueType):WasmLocalRef {
			var key = ValueText.of(valueType), existing = encodedLocals.get(key);
			if (existing != null)
				return existing;
			var created = builder.local('encoded_$key', valueType);
			encodedLocals.set(key, created);
			return created;
		}
		forStorage(builder, elementType, (builder, stored) -> {
			var kind = encodedKind(stored),
				encoded = encodedLocal(WasmLinearArrays.elementValue(stored));
			pushEncoded(builder, kind, stored.match(Dyn), array, value);
			if (stored.match(F32))
				builder.emit(F32DemoteF64);
			builder.localSet(encoded);
			builder.localGet(array);
			for (local in before)
				builder.localGet(local);
			builder.localGet(encoded);
			builder.call(builder.functionRef(concrete('__array_${operation}_${IrArrayNatives.kindOf(stored)}')));
		}, result);
	}

	/** Call the stride-compatible concrete operation; element bytes are copied without interpretation. */
	function dispatchStride(builder:WasmFunctionBuilder, operation:String, array:WasmLocalRef,
			pushArguments:(WasmFunctionBuilder) -> Void,
			?result:WasmValueType):Void {
		var strideOf = stride(),
			width = builder.local("width", I32),
			widths = [for (candidate in [8, 2, 1]) if (ofWidth(candidate).length > 0) candidate];
		builder.localGet(array);
		builder.call(builder.functionRef(strideOf));
		builder.localSet(width);
		// Each width's operation copies elements of that size; four bytes covers Int, Bool and references.
		function from(builder:WasmFunctionBuilder, index:Int):Void {
			var kind = index == widths.length ? "i32" : IrArrayNatives.kindOf(ofWidth(widths[index])[0]);
			if (index == widths.length) {
				pushArguments(builder);
				builder.call(builder.functionRef(concrete('__array_${operation}_$kind')));
				return;
			}
			builder.localGet(width);
			builder.i32Const(widths[index]);
			builder.emit(I32Eq);
			builder.ifElse(builder -> {
				pushArguments(builder);
				builder.call(builder.functionRef(concrete('__array_${operation}_$kind')));
			}, builder -> from(builder, index + 1), result);
		}
		from(builder, 0);
	}

	// Natives.

	function addAllocTypedRef(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			length = builder.parameter("length", 0),
			elementType = builder.parameter("elementType", 1),
			array = builder.local("array", I32);
		builder.localGet(length);
		builder.call(builder.functionRef(concrete("__array_alloc_ref")));
		builder.localTee(array);
		builder.localGet(elementType);
		builder.emit(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
		builder.localGet(array);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** Concrete array views require exact storage; dynamic storage is retyped on the first view. */
	function addCheckCast(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			array = builder.parameter("array", 0),
			target = builder.parameter("target", 1),
			resolved = builder.local("resolved", I32),
			elementType = builder.local("elementType", I32);
		builder.localGet(array);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(0);
			builder.return_();
		});
		loadElementType(builder, array);
		builder.localSet(elementType);
		builder.localGet(array);
		builder.localSet(resolved);
		builder.emitAll(WasmLinearValueArrays.resolveForward(resolved));
		builder.emitAll([
			LocalGet(resolved),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq
		]);
		builder.if_(builder -> {
			isOneOf(builder, target, WasmArraySemantics.SCALAR_ELEMENT_TYPES);
			builder.if_(builder -> raiseMismatch(builder, elementType, target));
		});
		builder.localGet(elementType);
		builder.localGet(target);
		builder.emit(I32Eq);
		builder.if_(builder -> {
			builder.localGet(array);
			builder.return_();
		});
		// A checked Dynamic target denotes an open structure, which may view closed records.
		var records = elementTypes.filter(IrTypeTools.isRecordStorage);
		if (records.length > 0) {
			isOneOf(builder, target, [Dyn]);
			builder.if_(builder -> {
				isOneOf(builder, elementType, records);
				builder.if_(builder -> {
					builder.localGet(array);
					builder.return_();
				});
			});
		}
		isOneOf(builder, elementType, [Dyn]);
		builder.if_(builder -> {
			builder.localGet(array);
			builder.localGet(target);
			builder.call(builder.functionRef(retype()));
			builder.localGet(array);
			builder.return_();
		});
		raiseMismatch(builder, elementType, target);
		return module.addFunction(builder.finish());
	}

	/**
	 * Give dynamic storage its first concrete element type (`hx_array_retype`). Every element
	 * is validated before the array changes; primitive storage is converted into a new block.
	 */
	function retype():Int
		return recursiveHelper("__haxeon_array_retype", {parameters: [I32, I32], results: []}, builder -> {
			var array = builder.parameter("array", 0),
				target = builder.parameter("target", 1),
				length = builder.local("length", I32),
				index = builder.local("index", I32),
				value = builder.local("value", I32),
				source = builder.local("source", I32),
				data = builder.local("data", I32),
				capacity = builder.local("capacity", I32),
				targetStride = builder.local("targetStride", I32),
				valueType = builder.local("valueType", I32),
				slot = builder.local("slot", I32),
				check = accepts(),
				digits = intToString(),
				allocator = context.allocatorFunction;
			function forEachElement(builder:WasmFunctionBuilder, body:(WasmFunctionBuilder) -> Void):Void {
				var start = builder.body.length;
				builder.emitAll([
					LocalGet(source),
					LocalGet(index),
					I32Const(4),
					I32Mul,
					I32Add,
					I32Load(0),
					LocalSet(value)
				]);
				body(builder);
				var loopBody = builder.body.splice(start, builder.body.length - start);
				builder.emitAll(WasmArraySemantics.countedLoop(index, [LocalGet(length)], loopBody));
			}
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
			builder.localSet(length);
			builder.localGet(array);
			builder.emit(I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
			builder.localSet(source);
			forEachElement(builder, builder -> {
				builder.localGet(target);
				builder.localGet(value);
				builder.call(builder.functionRef(check));
				builder.i32Eqz();
				builder.if_(builder -> {
					var indexText = (builder:WasmFunctionBuilder) -> {
						var intString = digits;
						if (intString == null)
							builder.emit(Unreachable);
						else {
							builder.localGet(index);
							builder.call(builder.functionRef(intString));
						}
					};
					concatenate(builder, [
						literal(WasmArraySemantics.MSG_ELEMENT_TYPE_MISMATCH),
						literal("Dynamic"),
						literal(WasmArraySemantics.MSG_ARROW),
						typeNameOf(target),
						literal(WasmArraySemantics.MSG_ELEMENT_PREFIX),
						indexText,
						literal(WasmArraySemantics.MSG_IS),
						valueTypeNameOf(value),
						literal(WasmArraySemantics.MSG_CLOSE_PAREN)
					]);
					raise(builder, ElementTypeMismatch);
				});
			});
			isOneOf(builder, target, [Bool].concat(unboxed));
			builder.if_(builder -> {
				forStorage(builder, target,
					(builder, stored) -> builder.i32Const(stored.match(Dyn) ? 4 : WasmLayout.arrayStride(stored)), I32);
				builder.localSet(targetStride);
				builder.localGet(array);
				builder.emit(I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET));
				builder.localTee(capacity);
				builder.i32Eqz();
				builder.if_(builder -> {
					builder.i32Const(1);
					builder.localSet(capacity);
				});
				builder.localGet(capacity);
				builder.localGet(targetStride);
				builder.emit(I32Mul);
				builder.call(builder.functionRef(allocator));
				builder.localSet(data);
				// Primitive storage holds no references: stop scanning it.
				WasmLinearGc.appendGcClearScanReferences(builder.body, data);
				forEachElement(builder, builder -> {
					// Validation admitted only null-free numeric boxes for primitive storage.
					builder.localGet(value);
					builder.emit(I32Load(0));
					builder.localSet(valueType);
					builder.localGet(data);
					builder.localGet(index);
					builder.localGet(targetStride);
					builder.emit(I32Mul);
					builder.i32Add();
					builder.localSet(slot);
					// Unbox the payload that the value's own type holds, converted for the target storage.
					function payload(builder:WasmFunctionBuilder, type:IrType, convert:Array<WasmInstruction>):Void {
						builder.localGet(value);
						builder.emit((switch (type) {
							case F64: true;
							default: false;
						}) ? F64Load(WasmLayout.DYN_PAYLOAD_OFFSET) : (switch (type) {
							case I64: true;
							default: false;
						}) ? I64Load(WasmLayout.DYN_PAYLOAD_OFFSET) : I32Load(WasmLayout.DYN_PAYLOAD_OFFSET));
						builder.emitAll(convert);
					}
					function wide(builder:WasmFunctionBuilder):Void {
						boxIsOneOf(builder, valueType, [F64]);
						builder.ifElse(builder -> payload(builder, F64, []), builder -> {
							boxIsOneOf(builder, valueType, [I64]);
							builder.ifElse(builder -> payload(builder, I64, [F64ConvertI64S]),
								builder -> payload(builder, I32, [F64ConvertI32S]), F64);
						}, F64);
					}
					forStorage(builder, target, (builder, stored) -> {
						if (stored.match(Dyn))
							return;
						builder.localGet(slot);
						switch encodedKind(stored) {
							case F64:
								wide(builder);
							case I64:
								boxIsOneOf(builder, valueType, [I64]);
								builder.ifElse(builder -> payload(builder, I64, []),
									builder -> payload(builder, I32, [I64ExtendI32S]), I64);
							default:
								boxIsOneOf(builder, valueType, [I64]);
								builder.ifElse(builder -> payload(builder, I64, [I32WrapI64]),
									builder -> payload(builder, I32, []), I32);
						}
						if (stored.match(F32))
							builder.emit(F32DemoteF64);
						builder.emit(WasmLinearArrays.arrayStore(stored, 0));
					});
				});
				builder.localGet(array);
				builder.localGet(data);
				builder.emit(I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET));
				builder.localGet(array);
				builder.localGet(capacity);
				builder.emit(I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET));
			});
			builder.localGet(array);
			builder.localGet(target);
			builder.emit(I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET));
			// Arrays held as arrays of one element type take it, as validated above (`hx_array_adopt_elements`).
			var nested = nestedTypes();
			if (nested.length > 0) {
				isOneOf(builder, target, [for (entry in nested) entry.array]);
				builder.if_(builder -> forEachElement(builder, builder -> adoptNested(builder, target, value)));
			}
		});

	function addGet(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			array = builder.parameter("array", 0),
			index = builder.parameter("index", 1);
		builder.emitAll(WasmArraySemantics.indexOutOfBoundsCondition(index,
			[LocalGet(array), I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)]));
		builder.if_(builder -> {
			builder.i32Const(string(WasmArraySemantics.MSG_INDEX_OUT_OF_BOUNDS));
			raise(builder, IndexOutOfBounds);
		});
		builder.localGet(array);
		builder.localGet(index);
		builder.call(builder.functionRef(box()));
		builder.return_();
		return module.addFunction(builder.finish());
	}

	/** Write through the storage element type, converting first; an index outside the array raises (ADR 0031). */
	function addSet(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32, I32], results: []}),
			array = builder.parameter("array", 0),
			index = builder.parameter("index", 1),
			value = builder.parameter("value", 2),
			elementType = builder.local("elementType", I32),
			encodedI32 = builder.local("encodedI32", I32),
			encodedF64 = builder.local("encodedF64", F64),
			encodedI64 = builder.local("encodedI64", I64),
			strideLocal = builder.local("stride", I32),
			slot = builder.local("slot", I32);
		if (context.functions.exists(IrValueLaneRuntime.storageName(IrLaneStorageOperation.NewLike)))
			emitValueArrayGuard(builder, array, builder -> {
				emitValueArrayAcceptsCheck(builder, array, value);
				builder.emitAll([LocalGet(array), LocalGet(index), LocalGet(value), I32Const(0)]);
				emitValueArrayBridgeCall(builder, array, WasmLayout.VALUE_ARRAY_WRITE_BRIDGE_OFFSET,
					{parameters: [I32, I32, I32, I32], results: []});
			});
		loadElementType(builder, array);
		builder.localSet(elementType);
		function encodedLocal(stored:IrType):WasmLocalRef
			return switch encodedKind(stored) {
				case F64: encodedF64;
				case I64: encodedI64;
				default: encodedI32;
			};
		forStorage(builder, elementType, (builder, stored) -> {
			pushEncoded(builder, encodedKind(stored), stored.match(Dyn), array, value);
			builder.localSet(encodedLocal(stored));
		});
		// A length is never negative, so one unsigned compare also rejects a negative index.
		builder.localGet(index);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.emit(I32LtU);
		builder.i32Eqz();
		builder.if_(builder -> {
			builder.i32Const(string(WasmArraySemantics.MSG_INDEX_OUT_OF_BOUNDS));
			raise(builder, IndexOutOfBounds);
		});
		builder.localGet(array);
		builder.call(builder.functionRef(stride()));
		builder.localSet(strideLocal);
		slotAddress(builder, array, index, strideLocal);
		builder.localSet(slot);
		forStorage(builder, elementType, (builder, stored) -> {
			builder.localGet(slot);
			builder.localGet(encodedLocal(stored));
			if (stored.match(F32))
				builder.emit(F32DemoteF64);
			builder.emit(WasmLinearArrays.arrayStore(stored, 0));
		});
		return module.addFunction(builder.finish());
	}

	/** push, unshift and insert: encode for the storage, then run the concrete operation. */
	function addValueOperation(name:String, operation:String, positioned:Bool):Int {
		var parameters:Array<WasmValueType> = positioned ? [I32, I32, I32] : [I32, I32],
			results:Array<WasmValueType> = positioned ? [] : [I32],
			builder = new WasmFunctionBuilder(name,
				{
					parameters: parameters,
					results: results
				}),
			array = builder.parameter("array", 0),
			position = positioned ? builder.parameter("position", 1) : null,
			value = builder.parameter("value", positioned ? 2 : 1),
			elementType = builder.local("elementType", I32);
		if (context.functions.exists(IrValueLaneRuntime.storageName(IrLaneStorageOperation.NewLike))) {
			var at = builder.local("value-position", I32);
			emitValueArrayGuard(builder, array, builder -> {
				emitValueArrayAcceptsCheck(builder, array, value);
				var posIndex = position;
				if (operation != "push" && operation != "unshift" && posIndex == null)
					throw new InternalError("Positioned array insertion requires an index");
				builder.emitAll(WasmArraySemantics.emitDynamicValueArrayPosition(operation,
					[LocalGet(array), I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)], posIndex == null ? -1 : posIndex, at));
				// Each inserts: a push is an insert at the end, since a store never lengthens the array (ADR 0031).
				builder.emitAll([LocalGet(array), LocalGet(at), LocalGet(value), I32Const(1)]);
				emitValueArrayBridgeCall(builder, array, WasmLayout.VALUE_ARRAY_WRITE_BRIDGE_OFFSET,
					{parameters: [I32, I32, I32, I32], results: []});
				if (!positioned) builder.emitAll([LocalGet(array), I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)]);
			});
		}
		if (operation == "push") {
			loadElementType(builder, array);
			builder.localSet(elementType);
			dispatchEncoded(builder, operation, array, [], value, elementType, I32);
			builder.return_();
			return module.addFunction(builder.finish());
		}
		var length = builder.local("length", I32),
			target = builder.local("target", I32),
			nextTarget = builder.local("nextTarget", I32),
			strideLocal = builder.local("stride", I32),
			newLength = builder.local("newLength", I32);
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localSet(length);
		builder.localGet(array);
		builder.localGet(value);
		builder.call(builder.functionRef(concrete("__array_push_any")));
		builder.localSet(newLength);
		if (positioned) {
			if (position == null)
				throw new InternalError("Positioned array insertion requires an index");
			builder.emitAll(WasmArraySemantics.clampInsertIndex(position, length, target));
		} else {
			builder.i32Const(0);
			builder.localSet(target);
		}
		builder.localGet(target);
		builder.localGet(length);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.localGet(array);
			builder.call(builder.functionRef(stride()));
			builder.localSet(strideLocal);
			builder.localGet(target);
			builder.i32Const(1);
			builder.i32Add();
			builder.localSet(nextTarget);
			slotAddress(builder, array, nextTarget, strideLocal);
			slotAddress(builder, array, target, strideLocal);
			builder.localGet(length);
			builder.localGet(target);
			builder.i32Sub();
			builder.localGet(strideLocal);
			builder.emit(I32Mul);
			builder.emit(MemoryCopy);
			builder.localGet(array);
			builder.localGet(target);
			builder.localGet(value);
			builder.call(builder.functionRef(concrete("__array_set_any")));
		});
		if (!positioned) {
			builder.localGet(newLength);
			builder.return_();
		}
		return module.addFunction(builder.finish());
	}

	/** pop and shift: box the removed element, then remove it with the stride-compatible operation. */
	function addTake(name:String, operation:String, first:Bool, emptyMessage:String,
			emptyFailure:WasmRuntimeFailure):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: [I32]}),
			array = builder.parameter("array", 0),
			length = builder.local("length", I32),
			index = builder.local("index", I32),
			value = builder.local("value", I32);
		if (context.functions.exists(IrValueLaneRuntime.storageName(IrLaneStorageOperation.ReadValidity)))
			builder.emitAll(WasmLinearValueArrays.resolveForward(array));
		builder.localGet(array);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localTee(length);
		builder.i32Const(0);
		builder.emit(I32LeS);
		builder.if_(builder -> {
			builder.i32Const(string(emptyMessage));
			raise(builder, emptyFailure);
		});
		if (first)
			builder.i32Const(0);
		else {
			builder.localGet(length);
			builder.i32Const(1);
			builder.i32Sub();
		}
		builder.localSet(index);
		builder.localGet(array);
		builder.localGet(index);
		builder.call(builder.functionRef(box()));
		builder.localSet(value);
		if (context.functions.exists(IrValueLaneRuntime.name(IrValueLaneRole.Splice))) {
			builder.emitAll([
				LocalGet(array),
				I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
				I32Const(WasmLayout.VALUE_ARRAY_MARKER),
				I32Eq,
				If(null)
			].concat(WasmArraySemantics.emitDynamicValueArrayTakeTail(first, array, index, value,
				concrete(IrValueLaneRuntime.name(IrValueLaneRole.Splice)),
				concrete(IrValueLaneRuntime.name(IrValueLaneRole.Resize)))).concat([End]));
		}
		if (first) {
			builder.localGet(array);
			builder.i32Const(0);
			builder.call(builder.functionRef(concrete("__array_remove_at_any")));
		} else {
			// f64 and i32 variants move eight- and four-byte slots respectively; the result is dropped.
			var strideOf = stride();
			builder.localGet(array);
			builder.call(builder.functionRef(strideOf));
			builder.i32Const(8);
			builder.emit(I32Eq);
			builder.ifElse(builder -> {
				builder.localGet(array);
				builder.call(builder.functionRef(concrete('__array_${operation}_f64')));
				builder.emit(Drop);
			}, builder -> {
				builder.localGet(array);
				builder.call(builder.functionRef(concrete('__array_${operation}_i32')));
				builder.emit(Drop);
			});
		}
		builder.localGet(value);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	function addRemoveAt(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: []}),
			array = builder.parameter("array", 0),
			index = builder.parameter("index", 1),
			length = builder.local("length", I32),
			strideLocal = builder.local("stride", I32),
			next = builder.local("next", I32);
		if (context.functions.exists(IrValueLaneRuntime.storageName(IrLaneStorageOperation.ReadValidity)))
			builder.emitAll(WasmLinearValueArrays.resolveForward(array));
		builder.emitAll([
			LocalGet(array),
			I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
			LocalSet(length)
		].concat(WasmArraySemantics.indexOutOfBoundsCondition(index, [LocalGet(length)])).concat([If(null)]));
		builder.i32Const(string(WasmArraySemantics.MSG_INDEX_OUT_OF_BOUNDS));
		raise(builder, IndexOutOfBounds);
		builder.emit(End);
		emitValueArrayLaneDispatch(builder, array, [array, index], IrValueLaneRole.RemoveAt, false);
		builder.localGet(array);
		builder.call(builder.functionRef(stride()));
		builder.localSet(strideLocal);
		builder.emitAll([LocalGet(index), I32Const(1), I32Add, LocalSet(next)]);
		slotAddress(builder, array, index, strideLocal);
		slotAddress(builder, array, next, strideLocal);
		builder.emitAll([
			LocalGet(length),
			LocalGet(next),
			I32Sub,
			LocalGet(strideLocal),
			I32Mul,
			MemoryCopy,
			LocalGet(length),
			I32Const(1),
			I32Sub,
			LocalSet(length),
			LocalGet(array),
			LocalGet(length),
			I32Store(WasmLayout.ARRAY_LENGTH_OFFSET)
		]);
		slotAddress(builder, array, length, strideLocal);
		builder.emitAll([I32Const(0), LocalGet(strideLocal), MemoryFill, Return]);
		return module.addFunction(builder.finish());
	}

	/** Mixed storage concatenates into dynamic storage; equal storage keeps its element type. */
	function addConcat(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			left = builder.parameter("left", 0),
			right = builder.parameter("right", 1),
			leftLength = builder.local("leftLength", I32),
			result = builder.local("result", I32),
			index = builder.local("index", I32),
			boxed = builder.local("boxed", I32),
			hasInline = builder.local("has-inline", I32),
			read = box();
		if (context.functions.exists(IrValueLaneRuntime.name(IrValueLaneRole.Concat))) {
			function isValueArray(local:Int):Array<WasmInstruction>
				return [
					LocalGet(local),
					I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
					I32Const(WasmLayout.VALUE_ARRAY_MARKER),
					I32Eq
				];
			builder.emitAll(WasmLinearValueArrays.resolveForward(left));
			builder.emitAll(WasmLinearValueArrays.resolveForward(right));
			builder.emitAll(isValueArray(left).concat(isValueArray(right)).concat([I32Or, LocalSet(hasInline)]));
			builder.emitAll(WasmArraySemantics.emitCompatibleValueArrayConcat(left, right, isValueArray,
				concrete(IrValueLaneRuntime.storageName(IrLaneStorageOperation.Compatible)),
				concrete(IrValueLaneRuntime.name(IrValueLaneRole.Concat))));
		}
		loadElementType(builder, left);
		loadElementType(builder, right);
		builder.emit(I32Eq);
		builder.emitAll([LocalGet(hasInline), I32Eqz, I32And]);
		builder.if_(builder -> {
			dispatchStride(builder, "concat", left, builder -> {
				builder.localGet(left);
				builder.localGet(right);
			}, I32);
			builder.return_();
		});
		builder.localGet(left);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.localTee(leftLength);
		builder.localGet(right);
		builder.emit(I32Load(WasmLayout.ARRAY_LENGTH_OFFSET));
		builder.i32Add();
		builder.call(builder.functionRef(concrete("__array_alloc_ref")));
		builder.localSet(result);
		function copyFrom(source:WasmLocalRef, offset:Null<WasmLocalRef>):Void {
			var offsetLocal = offset,
				slotOffset:Array<WasmInstruction> = offsetLocal == null ? [LocalGet(index)] : [
					LocalGet(index),
					LocalGet(offsetLocal),
					I32Add
				];
			builder.emitAll(WasmArraySemantics.countedLoop(index,
				[LocalGet(source), I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)], [
					LocalGet(source),
					LocalGet(index),
					Call(read),
					LocalSet(boxed),
					LocalGet(result),
					I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET)
				].concat(slotOffset).concat([
					I32Const(4),
					I32Mul,
					I32Add,
					LocalGet(boxed),
					I32Store(0)
				])));
		}
		copyFrom(left, null);
		copyFrom(right, leftLength);
		builder.localGet(result);
		builder.return_();
		return module.addFunction(builder.finish());
	}

	function addReverse(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32], results: []}),
			array = builder.parameter("array", 0),
			left = builder.local("left", I32),
			right = builder.local("right", I32),
			leftVal = builder.local("leftVal", I32),
			rightVal = builder.local("rightVal", I32);
		emitValueArrayLaneDispatch(builder, array, [array], IrValueLaneRole.Reverse);
		var boxFn = box(), setAnyFn = concrete("__array_set_any");
		builder.emitAll(WasmArraySemantics.emitReverseLoop(left, right,
			[LocalGet(array), I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)], [
				LocalGet(array),
				LocalGet(left),
				Call(boxFn),
				LocalSet(leftVal),
				LocalGet(array),
				LocalGet(right),
				Call(boxFn),
				LocalSet(rightVal),
				LocalGet(array),
				LocalGet(left),
				LocalGet(rightVal),
				Call(setAnyFn),
				LocalGet(array),
				LocalGet(right),
				LocalGet(leftVal),
				Call(setAnyFn)
			]));
		return module.addFunction(builder.finish());
	}

	/** copy, slice and splice move element bytes, so the stride-compatible operation serves. */
	function addStorageOperation(name:String, operation:String, lane:IrValueLaneRole,
			parameters:Array<WasmValueType>,
			results:Array<WasmValueType>):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: parameters, results: results}),
			locals = [for (index in 0...parameters.length) builder.parameter('argument_$index', index)];
		emitValueArrayLaneDispatch(builder, locals[0], locals, lane);
		dispatchStride(builder, operation, locals[0], builder -> {
			for (local in locals)
				builder.localGet(local);
		}, results.length == 0 ? null : results[0]);
		if (results.length != 0)
			builder.return_();
		return module.addFunction(builder.finish());
	}

	function addResize(name:String):Int {
		var builder = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: []}),
			array = builder.parameter("array", 0),
			length = builder.parameter("length", 1);
		builder.localGet(length);
		builder.i32Const(0);
		builder.emit(I32LtS);
		builder.if_(builder -> {
			builder.i32Const(string(WasmArraySemantics.MSG_NEGATIVE_RESIZE));
			raise(builder, NegativeResize);
		});
		emitValueArrayLaneDispatch(builder, array, [array, length], IrValueLaneRole.Resize);
		dispatchStride(builder, "resize", array, builder -> {
			builder.localGet(array);
			builder.localGet(length);
		});
		return module.addFunction(builder.finish());
	}
}
