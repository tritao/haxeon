package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.runtime.WasmScalarAbi;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.IrTypeTools;
import runtime.NumberText;

/** Wasm GC objects, fields, arrays, array iterators and enums: the aggregate half of WasmGcRepresentation. */
@:allow(compiler.backend.wasm.gc.WasmGcRepresentation)
class WasmGcAggregates {
	final representation:WasmGcRepresentation;
	final gc:WasmGcContext;
	final plan:WasmGcTypePlan;

	public function new(representation:WasmGcRepresentation) {
		this.representation = representation;
		gc = representation.gc;
		plan = representation.plan;
	}

	/** Allocates a fresh non-null array of `element` with `lengthLocal` zero/null elements inline. */
	public function newArray(element:IrType, lengthLocal:Int, destination:Int):WasmLoweringResult {
		var alloc:Array<WasmInstruction> = [
			LocalGet(lengthLocal),
			I32Const(plan.runtimeTypeIds.id(element)),
			LocalGet(lengthLocal),
			I32Const(8),
			I32Add,
			ArrayNewDefault(plan.arrayStorageType(element))
		];
		return alloc.concat(newArrayWrapper(element, plan.arrayWrapperType(element)))
			.concat([LocalSet(destination)]);
	}

	/** Lowers an array runtime call inline, or returns UseDefault for one the module implements as a function. */
	function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		// Dynamic array views are shared module functions (WasmGcDynamicArrays).
		if (WasmGcDynamicArrays.isOperation(name))
			return UseDefault;
		if (name.startsWith("__array_alloc_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array allocator signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(output.type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_alloc_" + suffix)
				throw new InternalError('Wasm GC array allocator "$name" does not match its $element result type');
			var length = argumentLocals[0];
			var alloc:Array<WasmInstruction> = [
				LocalGet(length),
				I32Const(plan.runtimeTypeIds.id(element)),
				LocalGet(length),
				I32Const(8),
				I32Add,
				ArrayNewDefault(plan.arrayStorageType(element))
			];
			return alloc.concat(newArrayWrapper(element, plan.arrayWrapperType(element)))
				.concat([LocalSet(outputLocal)]);
		}
		if (name.startsWith("__array_copy_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array copy signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				resultElement = WasmGcRepresentation.requireArrayElement(output.type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_copy_" + suffix
				|| WasmGcTypePlan.typeKey(resultElement) != WasmGcTypePlan.typeKey(element))
				throw new InternalError('Wasm GC array copy "$name" does not match its $element array');
			return arrayCopy(element, argumentLocals[0], outputLocal);
		}
		if (name.startsWith("__array_concat_")) {
			if (arguments.length != 2 || argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC array concat signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				resultElement = WasmGcRepresentation.requireArrayElement(output.type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_concat_" + suffix
				|| WasmGcTypePlan.typeKey(WasmGcRepresentation.requireArrayElement(arguments[1].type))
				!= WasmGcTypePlan.typeKey(element)
				|| WasmGcTypePlan.typeKey(resultElement) != WasmGcTypePlan.typeKey(element))
				throw new InternalError('Wasm GC array concat "$name" does not match its $element arrays');
			return arrayConcat(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name.startsWith("__array_push_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array push signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_push_" + suffix)
				throw new InternalError('Wasm GC array push "$name" does not match its $element array');
			var lengthLocal = representation.allocateLocal(I32),
				arrayType = plan.arrayType(element),
				arrayLocal = argumentLocals[0];
			var body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(lengthLocal)
			];
			body = body.concat(arrayAppend(element, arrayLocal, lengthLocal, argumentLocals[1]));
			body = body.concat([LocalGet(lengthLocal), I32Const(1), I32Add, LocalSet(outputLocal)]);
			return body;
		}
		if (name.startsWith("__array_pop_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array pop signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_pop_" + suffix)
				throw new InternalError('Wasm GC array pop "$name" does not match its $element array');
			return arrayPop(element, argumentLocals[0], outputLocal);
		}
		if (name.startsWith("__array_resize_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case Void: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array resize signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_resize_" + suffix)
				throw new InternalError('Wasm GC array resize "$name" does not match its $element array');
			return arrayResize(element, argumentLocals[0], argumentLocals[1]);
		}
		if (name.startsWith("__array_splice_")) {
			if (arguments.length != 3 || argumentLocals.length != 3)
				throw new InternalError('Invalid Wasm GC array splice signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				resultElement = WasmGcRepresentation.requireArrayElement(output.type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_splice_" + suffix)
				throw new InternalError('Wasm GC array splice "$name" does not match its $element input array');
			if ((switch (arguments[1].type) {
				case I32: false;
				default: true;
			}) || (switch (arguments[2].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Wasm GC array splice "$name" requires I32 bounds, got ${compiler.ir.IrTypeIdentity.text(arguments[1].type)} and ${compiler.ir.IrTypeIdentity.text(arguments[2].type)}');
			return arraySplice(element, resultElement, argumentLocals[0], argumentLocals[1], argumentLocals[2],
				outputLocal);
		}
		if (name.startsWith("__array_remove_at_")) {
			if (arguments.length != 2 || argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC array remove-at signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type);
			if (name != "__array_remove_at_" + WasmGcRepresentation.arrayNativeSuffix(element))
				throw new InternalError('Invalid Wasm GC array remove-at type for "$name"');
			return arrayRemoveAt(element, argumentLocals[0], argumentLocals[1]);
		}
		if (name.startsWith("__array_slice_")) {
			if (arguments.length != 3 || argumentLocals.length != 3)
				throw new InternalError('Invalid Wasm GC array slice signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_slice_" + suffix
				|| WasmGcTypePlan.typeKey(WasmGcRepresentation.requireArrayElement(output.type))
				!= WasmGcTypePlan.typeKey(element)
				|| (switch (arguments[1].type) {
					case I32: false;
					default: true;
				})
					|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Wasm GC array slice "$name" does not match its $element array');
			return arraySlice(element, argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		return UseDefault;
	}

	public function newObject(typeName:String, destination:Int):Array<WasmInstruction> {
		var typeIndex = plan.objectType(typeName),
			body:Array<WasmInstruction> = [
				StructNewDefault(plan.objectType(typeName)),
				LocalSet(destination),
				LocalGet(destination),
				I32Const(plan.runtimeTypeIds.id(Obj(SymbolTable.intern(typeName)))),
				StructSet(typeIndex, 0)
			];
		var declaration:Null<compiler.ir.Ir.IrObject> = null;
		for (object in plan.program.objects)
			if (object.name == typeName)
				declaration = object;
		if (declaration != null) {
			var nativeLayout = declaration.nativeLayout;
			if (nativeLayout != null && plan.usesBytePayload(typeName))
				body = body.concat([
					LocalGet(destination),
					I32Const(nativeLayout.size),
					ArrayNewDefault(plan.byteArrayTypeIndex),
					StructSet(typeIndex, WasmGcTypePlan.PAYLOAD_BYTES_FIELD),
					LocalGet(destination),
					I32Const(0),
					StructSet(typeIndex, WasmGcTypePlan.PAYLOAD_OFFSET_FIELD)
				]);
		}
		return body;
	}

	public function fieldGet(object:IrValue, fieldName:String, destination:Int,
			objectLocal:Int):Array<WasmInstruction> {
		if (fieldName.startsWith(WasmScalarAbi.RESULT_FIELD_PREFIX)) {
			var index = NumberText.parseIntPrefix(fieldName.removePrefix(WasmScalarAbi.RESULT_FIELD_PREFIX)),
				results = representation.functionState().scalarResults.get(object.id);
			if (index == null || results == null)
				throw new InternalError('Missing scalar Wasm GC call result $fieldName');
			if (index < 0 || index >= results.length)
				throw new InternalError('Missing scalar Wasm GC call result $fieldName');
			return [LocalGet(results[index]), LocalSet(destination)];
		}
		var objectName = WasmGcRepresentation.requireObjectName(object.type),
			typeIndex = plan.objectType(objectName);
		if (fieldName == compiler.ir.IrReceiverCheck.CHECK_FIELD)
			return [LocalGet(objectLocal), StructGet(typeIndex, 0), Drop];
		var field:IrObjectField = plan.objectField(objectName, fieldName);
		if (plan.usesBytePayload(objectName) && field.nativeLayout != null)
			return field.nativeLayout.inlineRecord ? inlineRecordGet(field, destination, objectName,
				objectLocal) : nativeFieldGet(field, destination, objectName, objectLocal);
		var fieldIndex = plan.objectFieldIndex(objectName, fieldName);
		return [LocalGet(objectLocal), StructGet(typeIndex, fieldIndex), LocalSet(destination)];
	}

	public function fieldSet(object:IrValue, fieldName:String, objectLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var objectName = WasmGcRepresentation.requireObjectName(object.type),
			typeIndex = plan.objectType(objectName),
			field:IrObjectField = plan.objectField(objectName, fieldName);
		if (plan.usesBytePayload(objectName) && field.nativeLayout != null)
			return field.nativeLayout.inlineRecord ? inlineRecordSet(field, objectName, objectLocal,
				valueLocal) : nativeFieldSet(field, objectName, objectLocal, valueLocal);
		var fieldIndex = plan.objectFieldIndex(objectName, fieldName);
		var body:Array<WasmInstruction> = [LocalGet(objectLocal), LocalGet(valueLocal)];
		appendFieldNarrowing(body, field);
		body.push(StructSet(typeIndex, fieldIndex));
		return body;
	}

	static function appendFieldNarrowing(body:Array<WasmInstruction>, field:IrObjectField):Void {
		var native = compiler.ir.IrFieldStorage.scalar(field.type, field.nativeLayout),
			held = IrTypeTools.valueType(field.type);
		if (held.match(F32))
			return; // A Float32 is already at its storage width.
		if (native != null) {
			var bits = switch held {
				case I32: 32;
				case I64: 64;
				default: 0;
			};
			if (bits > 0 && native.size > 0 && native.size * 8 < bits) {
				var shift = bits - native.size * 8;
				body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
				body.push(bits == 64 ? I64Shl : I32Shl);
				body.push(bits == 64 ? I64Const(shift) : I32Const(shift));
				body.push(bits == 64 ? (native.signed ? I64ShrS : I64ShrU) : (native.signed ? I32ShrS : I32ShrU));
			}
		}
	}

	function nativeFieldGet(field:IrObjectField, destination:Int, objectName:String,
			objectLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Flat Wasm GC field "${field.name}" is missing layout metadata');
		var data = representation.allocateLocal(Ref({nullable: true, heap: Type(plan.byteArrayTypeIndex)})),
			offset = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = objectPayloadLocation(objectName, objectLocal, native.offset, data, offset);
		var load:Array<WasmInstruction>;
		if ((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case RawPtr: true;
			default: false;
		})) {
			if (native.size == 1 || native.size == 2 || native.size == 4)
				load = loadBytesI32(data, offset, native.size, native.signed);
			else
				throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${compiler.ir.IrTypeIdentity.text(field.type)}');
		} else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		})) {
			if (native.size == 4)
				load = loadBytesI32(data, offset, 4,
					native.signed).concat([native.signed ? I64ExtendI32S : I64ExtendI32U]);
			else if (native.size == 8)
				load = loadBytesI64(data, offset, 8, false);
			else
				throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${compiler.ir.IrTypeIdentity.text(field.type)}');
		} else if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && native.size == 4)
			load = loadBytesI32(data, offset, 4, false).concat([F32ReinterpretI32]);
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case F64: true;
			default: false;
		}) && native.size == 8)
			load = loadBytesI64(data, offset, 8, false).concat([F64ReinterpretI64]);
		else
			throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${compiler.ir.IrTypeIdentity.text(field.type)}');
		body = body.concat(load);
		body.push(LocalSet(destination));
		return body;
	}

	function nativeFieldSet(field:IrObjectField, objectName:String, objectLocal:Int,
			valueLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Flat Wasm GC field "${field.name}" is missing layout metadata');
		var isWide = native.size == 8,
			bits = representation.allocateLocal(isWide ? I64 : I32),
			data = representation.allocateLocal(Ref({
				nullable: true,
				heap: Type(plan.byteArrayTypeIndex)
			})),
			baseOffset = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [];
		if ((switch (IrTypeTools.valueType(field.type)) {
			case F32: true;
			default: false;
		}) && native.size == 4)
			body = [LocalGet(valueLocal), I32ReinterpretF32, LocalSet(bits)];
		else if (IrTypeTools.valueType(field.type).match(F64) && native.size == 8)
			body = [LocalGet(valueLocal), I64ReinterpretF64, LocalSet(bits)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 4)
			body = [LocalGet(valueLocal), I32WrapI64, LocalSet(bits)];
		else if ((switch (IrTypeTools.valueType(field.type)) {
			case I64: true;
			default: false;
		}) && native.size == 8)
			body = [LocalGet(valueLocal), LocalSet(bits)];
		else if (((switch (IrTypeTools.valueType(field.type)) {
			case I32, EnumTag(_): true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case Bool: true;
			default: false;
		}) || (switch (IrTypeTools.valueType(field.type)) {
			case RawPtr: true;
			default: false;
		})) && (native.size == 1 || native.size == 2 || native.size == 4))
			body = [LocalGet(valueLocal), LocalSet(bits)];
		else
			throw new InternalError('Unsupported flat Wasm GC field storage ${native.size} bytes for ${compiler.ir.IrTypeIdentity.text(field.type)}');
		body = body.concat(objectPayloadLocation(objectName, objectLocal, native.offset, data, baseOffset));
		for (byteIndex in 0...native.size) {
			body.push(LocalGet(data));
			body.push(LocalGet(baseOffset));
			if (byteIndex > 0) {
				body.push(I32Const(byteIndex));
				body.push(I32Add);
			}
			body.push(LocalGet(bits));
			if (byteIndex > 0) {
				body.push(isWide ? I64Const(byteIndex * 8) : I32Const(byteIndex * 8));
				body.push(isWide ? I64ShrU : I32ShrU);
			}
			if (isWide)
				body.push(I32WrapI64);
			body.push(ArraySet(plan.byteArrayTypeIndex));
		}
		return body;
	}

	function inlineRecordGet(field:IrObjectField, destination:Int, objectName:String,
			objectLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Inline flat Wasm GC field "${field.name}" is missing layout metadata');
		var childName = switch field.type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			case _: throw new InternalError('Inline flat Wasm GC field "${field.name}" is not a source struct');
		}, childType = plan.objectType(childName);
		return [
			StructNewDefault(childType),
			LocalSet(destination),
			LocalGet(destination),
			I32Const(plan.runtimeTypeIds.id(Obj(SymbolTable.intern(childName)))),
			StructSet(childType, 0),
			LocalGet(destination),
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), WasmGcTypePlan.PAYLOAD_BYTES_FIELD),
			StructSet(childType, WasmGcTypePlan.PAYLOAD_BYTES_FIELD),
			LocalGet(destination),
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), WasmGcTypePlan.PAYLOAD_OFFSET_FIELD),
			I32Const(native.offset),
			I32Add,
			StructSet(childType, WasmGcTypePlan.PAYLOAD_OFFSET_FIELD)
		];
	}

	function inlineRecordSet(field:IrObjectField, objectName:String, objectLocal:Int,
			valueLocal:Int):Array<WasmInstruction> {
		var native = field.nativeLayout;
		if (native == null)
			throw new InternalError('Inline flat Wasm GC field "${field.name}" is missing layout metadata');
		var childName = switch field.type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			case _: throw new InternalError('Inline flat Wasm GC field "${field.name}" is not a source struct');
		}, parentData = representation.allocateLocal(Ref({nullable: true, heap: Type(plan.byteArrayTypeIndex)})),
			childData = representation.allocateLocal(Ref({
				nullable: true,
				heap: Type(plan.byteArrayTypeIndex)
			})), parentOffset = representation.allocateLocal(I32), childOffset = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [];
		body = body.concat(objectPayloadLocation(objectName, objectLocal, native.offset, parentData, parentOffset));
		body = body.concat(objectPayloadLocation(childName, valueLocal, 0, childData, childOffset));
		for (byteIndex in 0...native.size)
			body = body.concat([
				LocalGet(parentData),
				LocalGet(parentOffset),
				I32Const(byteIndex),
				I32Add,
				LocalGet(childData),
				LocalGet(childOffset),
				I32Const(byteIndex),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				ArraySet(plan.byteArrayTypeIndex)
			]);
		return body;
	}

	function objectPayloadLocation(objectName:String, objectLocal:Int, fieldOffset:Int, data:Int,
			offset:Int):Array<WasmInstruction> {
		return [
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), WasmGcTypePlan.PAYLOAD_BYTES_FIELD),
			LocalSet(data),
			LocalGet(objectLocal),
			StructGet(plan.objectType(objectName), WasmGcTypePlan.PAYLOAD_OFFSET_FIELD),
			I32Const(fieldOffset),
			I32Add,
			LocalSet(offset)
		];
	}

	function loadBytesI32(data:Int, offset:Int, size:Int, signed:Bool):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(data), LocalGet(offset), ArrayGetUnsigned(plan.byteArrayTypeIndex)];
		for (byte in 1...size)
			body = body.concat([
				LocalGet(data),
				LocalGet(offset),
				I32Const(byte),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32Const(byte * 8),
				I32Shl,
				I32Or
			]);
		if (signed && size < 4) {
			var shift = 32 - size * 8;
			body = body.concat([I32Const(shift), I32Shl, I32Const(shift), I32ShrS]);
		}
		return body;
	}

	function loadBytesI64(data:Int, offset:Int, size:Int, signed:Bool):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			LocalGet(data),
			LocalGet(offset),
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I64ExtendI32U
		];
		for (byte in 1...size)
			body = body.concat([
				LocalGet(data),
				LocalGet(offset),
				I32Const(byte),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I64ExtendI32U,
				I64Const(byte * 8),
				I64Shl,
				I64Or
			]);
		if (signed && size < 8) {
			var shift = 64 - size * 8;
			body = body.concat([I64Const(shift), I64Shl, I64Const(shift), I64ShrS]);
		}
		return body;
	}

	function arraySlice(element:IrType, arrayLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			end = representation.allocateLocal(I32),
			resultLength = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(startArgument),
				LocalSet(start),
				LocalGet(endArgument),
				LocalSet(end)
			];
		body = body.concat(normalizeSliceBound(start, length));
		body = body.concat(normalizeSliceBound(end, length));
		body = body.concat([
			LocalGet(end),
			LocalGet(start),
			I32LtS,
			If(null),
			LocalGet(start),
			LocalSet(end),
			End,
			LocalGet(end),
			LocalGet(start),
			I32Sub,
			LocalSet(resultLength),
			LocalGet(resultLength),
			ArrayNewDefault(storageType),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(arrayLocal)
		]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(start),
			LocalGet(resultLength),
			ArrayCopy(storageType, storageType),
			LocalGet(resultLength),
			I32Const(plan.runtimeTypeIds.id(element)),
			LocalGet(storage)
		]);
		body = body.concat(newArrayWrapper(element, dataWrapper));
		body.push(LocalSet(destination));
		return body;
	}

	function dataWrapperCast(element:IrType):Array<WasmInstruction>
		return plan.isBaseWrapperArrayElement(element)
			? [RefCast({nullable: false, heap: Type(plan.arrayWrapperType(element))})] : [];

	function newArrayWrapper(element:IrType, wrapperType:Int):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [];
		if (plan.hasArrayForwardField(element))
			result.push(RefNull(None));
		result.push(StructNew(wrapperType));
		return result;
	}

	/** Constructs a fresh mutable primitive array initialized from passive data segment `dataIndex`. */
	public function arrayFromData(element:IrType, length:Int, dataIndex:Int, destination:Int):WasmLoweringResult {
		var body:Array<WasmInstruction> = [
			I32Const(length),
			I32Const(plan.runtimeTypeIds.id(element)),
			I32Const(0),
			I32Const(length),
			ArrayNewData(plan.arrayStorageType(element), dataIndex)
		];
		return body.concat(newArrayWrapper(element, plan.arrayWrapperType(element)))
			.concat([LocalSet(destination)]);
	}

	function arrayCopy(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			length = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(start)
			];
		return body.concat(arraySlice(element, arrayLocal, start, length, destination));
	}

	function arrayConcat(element:IrType, leftLocal:Int, rightLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			totalLength = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(rightLength),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32Add,
				LocalSet(totalLength),
				LocalGet(totalLength),
				ArrayNewDefault(storageType),
				LocalSet(storage),
				LocalGet(storage),
				I32Const(0),
				LocalGet(leftLocal)
			];
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			I32Const(0),
			LocalGet(leftLength),
			ArrayCopy(storageType, storageType),
			LocalGet(storage),
			LocalGet(leftLength),
			LocalGet(rightLocal)
		]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			I32Const(0),
			LocalGet(rightLength),
			ArrayCopy(storageType, storageType),
			LocalGet(totalLength),
			I32Const(plan.runtimeTypeIds.id(element)),
			LocalGet(storage)
		]);
		return body.concat(newArrayWrapper(element, dataWrapper)).concat([LocalSet(destination)]);
	}

	function arrayPop(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			newLength = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(length),
				I32Eqz,
				If(null)
			];
		body = body.concat(representation.bytes.trapInstructions(EmptyPop));
		body = body.concat([
			End,
			LocalGet(arrayLocal)
		]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalSet(storage),
			LocalGet(length),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			LocalGet(newLength),
			plan.arrayElementGet(element)
		]).concat(plan.arrayElementCast(element)).concat([
			LocalSet(destination),
			LocalGet(storage),
			LocalGet(newLength)
		]);
		body = body.concat(representation.zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
		return body;
	}

	function arrayResize(element:IrType, arrayLocal:Int, requestedLength:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			capacity = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			newStorage = representation.allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			body:Array<WasmInstruction> = [LocalGet(requestedLength), I32Const(0), I32LtS, If(null)];
		body = body.concat(representation.bytes.trapInstructions(NegativeResize));
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			LocalSet(length),
			LocalGet(arrayLocal)
		]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalSet(storage),
			LocalGet(storage),
			ArrayLen,
			LocalSet(capacity),
			LocalGet(requestedLength),
			LocalGet(capacity),
			I32LeS,
			If(null),
			LocalGet(length),
			LocalGet(requestedLength),
			I32LtS,
			If(null),
			LocalGet(length),
			LocalSet(index),
			Loop(null),
			LocalGet(index),
			LocalGet(requestedLength),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(index)
		]);
		body = body.concat(representation.zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			Else,
			LocalGet(requestedLength),
			LocalGet(length),
			I32LtS,
			If(null),
			LocalGet(requestedLength),
			LocalSet(index),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(index)
		]);
		body = body.concat(representation.zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			End,
			End,
			Else,
			LocalGet(capacity),
			I32Const(2),
			I32Mul,
			LocalSet(capacity),
			LocalGet(capacity),
			LocalGet(requestedLength),
			I32LtS,
			If(null),
			LocalGet(requestedLength),
			LocalSet(capacity),
			End,
			LocalGet(capacity),
			ArrayNewDefault(storageType),
			LocalSet(newStorage),
			LocalGet(newStorage),
			I32Const(0),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			ArrayCopy(storageType, storageType),
			LocalGet(arrayLocal)
		]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			LocalGet(newStorage),
			StructSet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			End
		]);
		body = body.concat([
			LocalGet(arrayLocal),
			LocalGet(requestedLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
		return body;
	}

	function arraySplice(element:IrType, resultElement:IrType, arrayLocal:Int, startArgument:Int, countArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			resultDataWrapper = plan.arrayWrapperType(resultElement),
			resultStorageType = plan.arrayStorageType(resultElement),
			length = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			count = representation.allocateLocal(I32),
			newLength = representation.allocateLocal(I32),
			tailLength = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			removedStorage = representation.allocateLocal(Ref({nullable: false, heap: Type(resultStorageType)})),
			removedArray = representation.allocateLocal(Ref({nullable: false, heap: Type(resultDataWrapper)})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(startArgument),
				LocalSet(start)
			];
		body = body.concat(normalizeSliceBound(start, length));
		body = body.concat([
			LocalGet(countArgument),
			LocalSet(count),
			LocalGet(count),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(count),
			End,
			LocalGet(length),
			LocalGet(start),
			I32Sub,
			LocalSet(tailLength),
			LocalGet(tailLength),
			LocalGet(count),
			I32LtS,
			If(null),
			LocalGet(tailLength),
			LocalSet(count),
			End,
			LocalGet(length),
			LocalGet(count),
			I32Sub,
			LocalSet(newLength),
			LocalGet(arrayLocal)
		]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalSet(storage),
			LocalGet(count),
			ArrayNewDefault(resultStorageType),
			LocalSet(removedStorage),
			LocalGet(count),
			I32Const(plan.runtimeTypeIds.id(resultElement)),
			LocalGet(removedStorage)
		]);
		body = body.concat(newArrayWrapper(resultElement, resultDataWrapper));
		body = body.concat([
			LocalSet(removedArray),
			LocalGet(removedStorage),
			I32Const(0),
			LocalGet(storage),
			LocalGet(start),
			LocalGet(count),
			ArrayCopy(resultStorageType, storageType),
			LocalGet(length),
			LocalGet(start),
			I32Sub,
			LocalGet(count),
			I32Sub,
			LocalSet(tailLength),
			LocalGet(storage),
			LocalGet(start),
			LocalGet(storage),
			LocalGet(start),
			LocalGet(count),
			I32Add,
			LocalGet(tailLength),
			ArrayCopy(storageType, storageType),
			LocalGet(newLength),
			LocalSet(index),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			If(null),
			LocalGet(storage),
			LocalGet(index)
		]);
		body = body.concat(representation.zeroValue(element));
		body = body.concat([
			ArraySet(storageType),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			LocalGet(removedArray),
			LocalSet(destination)
		]);
		return body;
	}

	function arrayRemoveAt(element:IrType, arrayLocal:Int, index:Int):Array<WasmInstruction> {
		var wrapper = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			newLength = representation.allocateLocal(I32),
			body = representation.bytes.checkedIndex(index, arrayLocal, wrapper);
		body = body.concat([LocalGet(arrayLocal)]);
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalSet(storage),
			LocalGet(arrayLocal),
			StructGet(wrapper, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			LocalGet(index),
			LocalGet(storage),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalGet(newLength),
			LocalGet(index),
			I32Sub,
			ArrayCopy(storageType, storageType),
			LocalGet(storage),
			LocalGet(newLength)
		]);
		body = body.concat(representation.zeroValue(element));
		return body.concat([
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(newLength),
			StructSet(wrapper, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
	}

	function normalizeSliceBound(bound:Int, length:Int):Array<WasmInstruction>
		return [
			LocalGet(bound),
			I32Const(0),
			I32LtS,
			If(null),
			LocalGet(bound),
			LocalGet(length),
			I32Add,
			LocalSet(bound),
			End,
			LocalGet(bound),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(bound),
			Else,
			LocalGet(length),
			LocalGet(bound),
			I32LtS,
			If(null),
			LocalGet(length),
			LocalSet(bound),
			End,
			End
		];

	/**
	 * A read compares the index with the array's length unless BCE proved it (`proven`). The engine checks the index
	 * against the storage, which may be longer than the array, so only a proof may leave the compare out.
	 */
	public function arrayGet(array:IrValue, index:IrValue, destination:Int, arrayLocal:Int, indexLocal:Int,
			proven:Bool):WasmLoweringResult {
		var element = WasmGcRepresentation.requireArrayElement(array.type),
			wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element);
		var body:Array<WasmInstruction> = proven ? [] : representation.bytes.checkedIndex(indexLocal, arrayLocal,
			wrapperType);
		body.push(LocalGet(arrayLocal));
		body = body.concat(dataWrapperCast(element));
		body = body.concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(indexLocal),
			plan.arrayElementGet(element)
		]).concat(plan.arrayElementCast(element)).concat([
			LocalSet(destination)
		]);
		return body;
	}

	/** A write stays inside the array, as a read does (ADR 0031): the same checked index. */
	public function arraySet(array:IrValue, index:IrValue, value:IrValue, arrayLocal:Int, indexLocal:Int,
			valueLocal:Int, proven:Bool):WasmLoweringResult {
		var element = WasmGcRepresentation.requireArrayElement(array.type),
			wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element);
		var check:Array<WasmInstruction> = proven ? [] : representation.bytes.checkedIndex(indexLocal, arrayLocal,
			wrapperType);
		return check.concat([LocalGet(arrayLocal)]).concat(dataWrapperCast(element)).concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(indexLocal),
			LocalGet(valueLocal),
			ArraySet(storageType)
		]);
	}

	/**
	 * Stores `valueLocal` at `lengthLocal`, the array's length, and lengthens the array by one: push, the one write past the
	 * end. Full storage is replaced by one of twice the capacity, at least one element.
	 */
	function arrayAppend(element:IrType, arrayLocal:Int, lengthLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element),
			storageType = plan.arrayStorageType(element),
			storageLocal = arrayStorageLocal(element),
			capacity = arrayCapacity(),
			castPrefix:Array<WasmInstruction> = [],
			holderLocal = arrayLocal;
		if (plan.isBaseWrapperArrayElement(element)) {
			holderLocal = representation.allocateLocal(Ref({nullable: false, heap: Type(dataWrapper)}));
			castPrefix = [
				LocalGet(arrayLocal),
				RefCast({nullable: false, heap: Type(dataWrapper)}),
				LocalSet(holderLocal)
			];
		}
		var storage:Array<WasmInstruction> = [
			LocalGet(holderLocal),
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex())
		];
		return castPrefix.concat(storage).concat([
			ArrayLen,
			LocalGet(lengthLocal),
			I32LeU,
			If(null),
			LocalGet(lengthLocal),
			I32Const(2),
			I32Mul,
			LocalSet(capacity),
			LocalGet(capacity),
			I32Eqz,
			If(null),
			I32Const(1),
			LocalSet(capacity),
			End,
			LocalGet(capacity),
			ArrayNewDefault(storageType),
			LocalSet(storageLocal),
			LocalGet(storageLocal),
			I32Const(0)
		]).concat(storage).concat([
			I32Const(0),
			LocalGet(lengthLocal),
			ArrayCopy(storageType, storageType),
			LocalGet(holderLocal),
			LocalGet(storageLocal),
			StructSet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			End
		]).concat(storage).concat([
			LocalGet(lengthLocal),
			LocalGet(valueLocal),
			ArraySet(storageType),
			LocalGet(arrayLocal),
			LocalGet(lengthLocal),
			I32Const(1),
			I32Add,
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
	}

	function arrayStorageLocal(element:IrType):Int {
		var context = representation.functionState(),
			key = WasmGcTypePlan.typeKey(element),
			local = context.arrayStorageLocals.get(key);
		if (local == null) {
			local = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.arrayStorageType(element))}));
			context.arrayStorageLocals.set(key, local);
		}
		return local;
	}

	function arrayCapacity():Int {
		var context = representation.functionState();
		if (context.arrayCapacityLocal == null)
			context.arrayCapacityLocal = representation.allocateLocal(I32);
		return context.arrayCapacityLocal;
	}

	public function arraySize(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult {
		var element = WasmGcRepresentation.requireArrayElement(array.type),
			wrapperType = plan.arrayType(element);
		if (plan.isBaseWrapperArrayElement(element) && plan.canForwardArrays()) {
			var resolved = representation.allocateLocal(Ref({nullable: true, heap: Type(wrapperType)}));
			return [
				LocalGet(arrayLocal),
				LocalSet(resolved)
			].concat(WasmGcValueArrays.resolveForward(plan, resolved)).concat([
				LocalGet(resolved),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(destination)
			]);
		}
		return [
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			LocalSet(destination)
		];
	}

	public function iteratorNew(array:IrValue, destination:Int, arrayLocal:Int):WasmLoweringResult {
		var element = WasmGcRepresentation.requireArrayElement(array.type),
			iteratorType = plan.iteratorType(element);
		return [
			LocalGet(arrayLocal),
			I32Const(0),
			StructNew(iteratorType),
			LocalSet(destination)
		];
	}

	function valueIteratorArray(iterator:IrValue, destination:Int, iteratorLocal:Int):Array<WasmInstruction> {
		var iteratorType = plan.iteratorType(WasmGcRepresentation.requireIteratorElement(iterator.type));
		return [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			LocalSet(destination)
		];
	}

	function valueIteratorAdvance(iterator:IrValue, destination:Int, iteratorLocal:Int):Array<WasmInstruction> {
		var element = WasmGcRepresentation.requireIteratorElement(iterator.type),
			iteratorType = plan.iteratorType(element),
			arrayType = plan.arrayType(element),
			position = WasmGcTypePlan.iteratorPositionFieldIndex();
		var body:Array<WasmInstruction> = [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, position),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtS,
			If(null),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, position),
			LocalSet(destination),
			LocalGet(iteratorLocal),
			LocalGet(destination),
			I32Const(1),
			I32Add,
			StructSet(iteratorType, position),
			Else
		];
		body = body.concat(representation.bytes.trapInstructions(IteratorExhausted));
		body.push(End);
		return body;
	}

	public function iteratorHasNext(iterator:IrValue, destination:Int, iteratorLocal:Int):WasmLoweringResult {
		var element = WasmGcRepresentation.requireIteratorElement(iterator.type),
			iteratorType = plan.iteratorType(element),
			arrayType = plan.arrayType(element);
		return [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtS,
			LocalSet(destination)
		];
	}

	public function iteratorNext(iterator:IrValue, output:IrValue, destination:Int,
			iteratorLocal:Int):WasmLoweringResult {
		var element = WasmGcRepresentation.requireIteratorElement(iterator.type),
			iteratorType = plan.iteratorType(element),
			arrayType = plan.arrayType(element),
			dataWrapper = plan.arrayWrapperType(element);
		var body:Array<WasmInstruction> = [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex()),
			StructGet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtS,
			If(null),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorArrayFieldIndex())
		];
		// Dynamic and structure iterators may walk storage of any element type; read it like Array<Dynamic>.
		var readAny = (switch (element) {
			case Dyn, Structure(_): true;
			default: false;
		}) ? gc.functions.get("__array_get_any") : null;
		body = body.concat(readAny != null ? [
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			Call(readAny)
		] : dataWrapperCast(element).concat([
			StructGet(dataWrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			plan.arrayElementGet(element)
		]).concat(plan.arrayElementCast(element)));
		body = body.concat([
			LocalSet(destination),
			LocalGet(iteratorLocal),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			I32Const(1),
			I32Add,
			StructSet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			Else
		]);
		body = body.concat(representation.bytes.trapInstructions(IteratorExhausted));
		body.push(End);
		return body;
	}

	public function makeEnum(typeName:String, constructor:Int, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		var meta = (plan.enumId(typeName) << 1) | (arguments.length == 0 ? 1 : 0);
		if (arguments.length == 0) {
			var global = gc.enumCaseGlobal(typeName, constructor);
			return [
				GlobalGet(global),
				RefIsNull,
				If(null),
				I32Const(constructor),
				I32Const(meta),
				StructNew(plan.enumConstructorType(typeName, constructor)),
				GlobalSet(global),
				End,
				GlobalGet(global),
				LocalSet(destination)
			];
		}
		var body:Array<WasmInstruction> = [I32Const(constructor), I32Const(meta)];
		for (local in argumentLocals)
			body.push(LocalGet(local));
		body.push(StructNew(plan.enumConstructorType(typeName, constructor)));
		body.push(LocalSet(destination));
		return body;
	}

	public function enumIndex(value:IrValue, destination:Int, valueLocal:Int):WasmLoweringResult {
		var typeName = WasmGcRepresentation.requireEnumName(value.type);
		return [
			LocalGet(valueLocal),
			StructGet(plan.enumType(typeName), 0),
			LocalSet(destination)
		];
	}

	public function enumField(value:IrValue, constructor:Int, field:Int, destination:Int,
			valueLocal:Int):WasmLoweringResult {
		var typeName = WasmGcRepresentation.requireEnumName(value.type),
			constructorType = plan.enumConstructorType(typeName, constructor),
			fieldIndex = plan.enumFieldIndex(typeName, constructor, field);
		return [
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(constructorType)}),
			StructGet(constructorType, fieldIndex),
			LocalSet(destination)
		];
	}
}
