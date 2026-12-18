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

	/** Lowers an array runtime call inline, or returns UseDefault for one the module implements as a function. */
	function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		// Dynamic array views are shared module functions (WasmGcDynamicArrays).
		if (WasmGcDynamicArrays.isOperation(name))
			return UseDefault;
		if (name == "__array_join_bytes") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (WasmGcRepresentation.requireArrayElement(arguments[0].type)) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC Array<String>.join signature");
			return representation.strings.arrayJoinBytes(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_alloc_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array allocator signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(output.type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_alloc_" + suffix)
				throw new InternalError('Wasm GC array allocator "$name" does not match its $element result type');
			var length = argumentLocals[0];
			return [
				LocalGet(length),
				LocalGet(length),
				I32Const(8),
				I32Add,
				ArrayNewDefault(plan.arrayStorageType(element)),
				I32Const(plan.runtimeTypeIds.id(element)),
				StructNew(plan.arrayType(element)),
				LocalSet(outputLocal)
			];
		}
		if (StringTools.startsWith(name, "__array_copy_")) {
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
		if (StringTools.startsWith(name, "__array_concat_")) {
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
		if (StringTools.startsWith(name, "__array_push_")) {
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
		if (StringTools.startsWith(name, "__array_unshift_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array unshift signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_unshift_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[1].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array unshift "$name" does not match its $element array');
			return arrayUnshift(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_insert_")) {
			if (arguments.length != 3 || argumentLocals.length != 3 || (switch (output.type) {
				case Void: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array insert signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_insert_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[2].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array insert "$name" does not match its $element array');
			return arrayInsert(element, argumentLocals[0], argumentLocals[1], argumentLocals[2]);
		}
		if (StringTools.startsWith(name, "__array_pop_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array pop signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_pop_" + suffix)
				throw new InternalError('Wasm GC array pop "$name" does not match its $element array');
			return arrayPop(element, argumentLocals[0], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_reverse_")) {
			if (arguments.length != 1 || argumentLocals.length != 1 || (switch (output.type) {
				case Void: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array reverse signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_reverse_" + suffix)
				throw new InternalError('Wasm GC array reverse "$name" does not match its $element array');
			return arrayReverse(element, argumentLocals[0]);
		}
		if (StringTools.startsWith(name, "__array_resize_")) {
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
		if (StringTools.startsWith(name, "__array_shift_")) {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError('Invalid Wasm GC array shift signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_shift_" + suffix)
				throw new InternalError('Wasm GC array shift "$name" does not match its $element array');
			return arrayShift(element, argumentLocals[0], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_splice_")) {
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
		if (StringTools.startsWith(name, "__array_remove_at_")) {
			if (arguments.length != 2 || argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC array remove-at signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type);
			if (name != "__array_remove_at_" + WasmGcRepresentation.arrayNativeSuffix(element))
				throw new InternalError('Invalid Wasm GC array remove-at type for "$name"');
			return arrayRemoveAt(element, argumentLocals[0], argumentLocals[1]);
		}
		if (StringTools.startsWith(name, "__array_remove_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case Bool: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array remove signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_remove_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[1].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array remove "$name" does not match its $element array');
			return arrayRemove(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_index_of_")) {
			if (arguments.length != 2 || argumentLocals.length != 2 || (switch (output.type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC array indexOf signature for "$name"');
			var element = WasmGcRepresentation.requireArrayElement(arguments[0].type),
				suffix = WasmGcRepresentation.arrayNativeSuffix(element);
			if (name != "__array_index_of_" + suffix
				|| WasmGcTypePlan.typeKey(arguments[1].type) != WasmGcTypePlan.typeKey(IrTypeTools.valueType(element)))
				throw new InternalError('Wasm GC array indexOf "$name" does not match its $element array');
			return arrayIndexOf(element, argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (StringTools.startsWith(name, "__array_slice_")) {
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
		if (StringTools.startsWith(fieldName, WasmScalarAbi.RESULT_FIELD_PREFIX)) {
			var index = Std.parseInt(fieldName.substr(WasmScalarAbi.RESULT_FIELD_PREFIX.length)),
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

	function arrayIndexOf(element:IrType, arrayLocal:Int, valueLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			value = representation.allocateLocal(representation.valueType(element)),
			equal = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(index),
				I32Const(-1),
				LocalSet(destination),
				Loop(null),
				LocalGet(index),
				LocalGet(length),
				I32LtS,
				If(null),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalGet(index),
				plan.arrayElementGet(element),
				LocalSet(value)
			];
		body = body.concat(arrayValueEqual(element, value, valueLocal, equal));
		body = body.concat([
			LocalGet(equal),
			If(null),
			LocalGet(destination),
			I32Const(-1),
			I32Eq,
			If(null),
			LocalGet(index),
			LocalSet(destination),
			End,
			End,
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End
		]);
		return body;
	}

	function arrayValueEqual(element:IrType, left:Int, right:Int, destination:Int):Array<WasmInstruction> {
		if ((switch (element) {
			case Bytes: true;
			default: false;
		})) {
			var body:Array<WasmInstruction> = [
				LocalGet(left),
				LocalGet(right),
				RefEq,
				LocalSet(destination),
				LocalGet(destination),
				I32Eqz,
				If(null),
				LocalGet(left),
				RefIsNull,
				If(null),
				LocalGet(right),
				RefIsNull,
				LocalSet(destination),
				Else,
				LocalGet(right),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(destination),
				Else
			];
			body = body.concat(representation.strings.bytesEqual(destination, left, right));
			body = body.concat([End, End, End]);
			return body;
		}
		return switch representation.valueType(element) {
			case F32: [LocalGet(left), LocalGet(right), F32Eq, LocalSet(destination)];
			case F64: [LocalGet(left), LocalGet(right), F64Eq, LocalSet(destination)];
			case I64: [LocalGet(left), LocalGet(right), I64Eq, LocalSet(destination)];
			case Ref({heap: Any}): [
				LocalGet(left), RefCast({nullable: true, heap: Eq}),
				LocalGet(right), RefCast({
					nullable: true,
					heap: Eq
				}),
				RefEq, LocalSet(destination)
			];
			case Ref(_): [LocalGet(left), LocalGet(right), RefEq, LocalSet(destination)];
			default: [LocalGet(left), LocalGet(right), I32Eq, LocalSet(destination)];
		};
	}

	function arraySlice(element:IrType, arrayLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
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
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalGet(start),
			LocalGet(resultLength),
			ArrayCopy(storageType, storageType),
			LocalGet(resultLength),
			LocalGet(storage),
			I32Const(plan.runtimeTypeIds.id(element)),
			StructNew(wrapperType),
			LocalSet(destination)
		]);
		return body;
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
				LocalGet(leftLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				I32Const(0),
				LocalGet(leftLength),
				ArrayCopy(storageType, storageType),
				LocalGet(storage),
				LocalGet(leftLength),
				LocalGet(rightLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				I32Const(0),
				LocalGet(rightLength),
				ArrayCopy(storageType, storageType),
				LocalGet(totalLength),
				LocalGet(storage),
				I32Const(plan.runtimeTypeIds.id(element)),
				StructNew(wrapperType),
				LocalSet(destination)
			];
		return body;
	}

	function arrayPop(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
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
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalSet(storage),
			LocalGet(length),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			LocalGet(newLength),
			plan.arrayElementGet(element),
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

	function arrayReverse(element:IrType, arrayLocal:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			left = representation.allocateLocal(I32),
			right = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			leftValue = representation.allocateLocal(representation.valueType(element)),
			rightValue = representation.allocateLocal(representation.valueType(element)),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(left),
				LocalGet(length),
				I32Const(1),
				I32Sub,
				LocalSet(right),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalSet(storage),
				Loop(null),
				LocalGet(left),
				LocalGet(right),
				I32LtS,
				If(null),
				LocalGet(storage),
				LocalGet(left),
				plan.arrayElementGet(element),
				LocalSet(leftValue),
				LocalGet(storage),
				LocalGet(right),
				plan.arrayElementGet(element),
				LocalSet(rightValue),
				LocalGet(storage),
				LocalGet(left),
				LocalGet(rightValue),
				ArraySet(storageType),
				LocalGet(storage),
				LocalGet(right),
				LocalGet(leftValue),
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
			];
		return body;
	}

	function arrayUnshift(element:IrType, arrayLocal:Int, valueLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			requiredLength = representation.allocateLocal(I32),
			capacity = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			newStorage = representation.allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalSet(storage),
				LocalGet(length),
				I32Const(1),
				I32Add,
				LocalSet(requiredLength),
				LocalGet(storage),
				ArrayLen,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(capacity),
				I32Const(2),
				I32Mul,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(requiredLength),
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
				LocalGet(newStorage),
				LocalSet(storage),
				End,
				LocalGet(storage),
				I32Const(1),
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				ArrayCopy(storageType, storageType),
				LocalGet(storage),
				I32Const(0),
				LocalGet(valueLocal),
				ArraySet(storageType),
				LocalGet(arrayLocal),
				LocalGet(storage),
				StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				LocalGet(arrayLocal),
				LocalGet(requiredLength),
				StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalGet(requiredLength),
				LocalSet(destination)
			];
		return body;
	}

	function arrayInsert(element:IrType, arrayLocal:Int, indexArgument:Int, valueLocal:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			length = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			requiredLength = representation.allocateLocal(I32),
			capacity = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(storageType)
			})),
			newStorage = representation.allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			body:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				LocalGet(indexArgument),
				LocalSet(index),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(storageType)
				}),
				LocalSet(storage),
				LocalGet(index),
				I32Const(0),
				I32LtS,
				If(null),
				LocalGet(index),
				LocalGet(length),
				I32Add,
				LocalSet(index),
				End,
				LocalGet(index),
				I32Const(0),
				I32LtS,
				If(null),
				I32Const(0),
				LocalSet(index),
				End,
				LocalGet(length),
				LocalGet(index),
				I32LtS,
				If(null),
				LocalGet(length),
				LocalSet(index),
				End,
				LocalGet(index),
				LocalSet(start),
				LocalGet(length),
				I32Const(1),
				I32Add,
				LocalSet(requiredLength),
				LocalGet(storage),
				ArrayLen,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(capacity),
				I32Const(2),
				I32Mul,
				LocalSet(capacity),
				LocalGet(capacity),
				LocalGet(requiredLength),
				I32LtS,
				If(null),
				LocalGet(requiredLength),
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
				LocalGet(newStorage),
				LocalSet(storage),
				End,
				LocalGet(length),
				LocalSet(index),
				Loop(null),
				LocalGet(start),
				LocalGet(index),
				I32LtS,
				If(null),
				LocalGet(index),
				I32Const(1),
				I32Sub,
				LocalSet(index),
				LocalGet(storage),
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalGet(storage),
				LocalGet(index),
				I32Const(1),
				ArrayCopy(storageType, storageType),
				Br(1),
				End,
				End,
				LocalGet(storage),
				LocalGet(index),
				LocalGet(valueLocal),
				ArraySet(storageType),
				LocalGet(arrayLocal),
				LocalGet(storage),
				StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				LocalGet(arrayLocal),
				LocalGet(requiredLength),
				StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
			];
		return body;
	}

	function arrayResize(element:IrType, arrayLocal:Int, requestedLength:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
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
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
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
			LocalGet(arrayLocal),
			LocalGet(newStorage),
			StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			End
		]);
		body = body.concat([
			LocalGet(arrayLocal),
			LocalGet(requestedLength),
			StructSet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex())
		]);
		return body;
	}

	function arrayShift(element:IrType, arrayLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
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
		body = body.concat(representation.bytes.trapInstructions(EmptyShift));
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			plan.arrayElementGet(element),
			LocalSet(destination),
			LocalGet(length),
			I32Const(1),
			I32Sub,
			LocalSet(newLength),
			LocalGet(storage),
			I32Const(0),
			LocalGet(storage),
			I32Const(1),
			LocalGet(newLength),
			ArrayCopy(storageType, storageType),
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

	function arraySplice(element:IrType, resultElement:IrType, arrayLocal:Int, startArgument:Int, countArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element),
			resultWrapperType = plan.arrayType(resultElement),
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
			removedArray = representation.allocateLocal(Ref({nullable: false, heap: Type(resultWrapperType)})),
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
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalSet(storage),
			LocalGet(count),
			ArrayNewDefault(resultStorageType),
			LocalSet(removedStorage),
			LocalGet(count),
			LocalGet(removedStorage),
			I32Const(plan.runtimeTypeIds.id(resultElement)),
			StructNew(resultWrapperType),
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
			storageType = plan.arrayStorageType(element),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(storageType)})),
			newLength = representation.allocateLocal(I32),
			body = representation.bytes.checkedIndex(index, arrayLocal, wrapper);
		body = body.concat([
			LocalGet(arrayLocal),
			StructGet(wrapper, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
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

	function arrayRemove(element:IrType, arrayLocal:Int, valueLocal:Int, destination:Int):Array<WasmInstruction> {
		var index = representation.allocateLocal(I32),
			count = representation.allocateLocal(I32),
			removedArray = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.arrayType(element))})),
			body = arrayIndexOf(element, arrayLocal, valueLocal, index);
		body = body.concat([
			LocalGet(index),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(destination),
			Else,
			I32Const(1),
			LocalSet(count)
		]);
		body = body.concat(arraySplice(element, element, arrayLocal, index, count, removedArray));
		body = body.concat([I32Const(1), LocalSet(destination), End]);
		return body;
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

	public function arrayGet(array:IrValue, index:IrValue, destination:Int, arrayLocal:Int,
			indexLocal:Int):WasmLoweringResult {
		var element = WasmGcRepresentation.requireArrayElement(array.type),
			wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element);
		var body:Array<WasmInstruction> = representation.bytes.checkedIndex(indexLocal, arrayLocal, wrapperType);
		body = body.concat([
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalGet(indexLocal),
			plan.arrayElementGet(element),
			LocalSet(destination)
		]);
		return body;
	}

	/** A write stays inside the array, as a read does (ADR 0031): the same checked index. */
	public function arraySet(array:IrValue, index:IrValue, value:IrValue, arrayLocal:Int, indexLocal:Int,
			valueLocal:Int):WasmLoweringResult {
		var element = WasmGcRepresentation.requireArrayElement(array.type),
			wrapperType = plan.arrayType(element),
			storageType = plan.arrayStorageType(element);
		return representation.bytes.checkedIndex(indexLocal, arrayLocal, wrapperType).concat([
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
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
			storageType = plan.arrayStorageType(element),
			storageLocal = arrayStorageLocal(element),
			capacity = arrayCapacity(),
			storage:Array<WasmInstruction> = [
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(storageType)})
			];
		return storage.concat([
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
			LocalGet(arrayLocal),
			LocalGet(storageLocal),
			StructSet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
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
			storageType = plan.arrayStorageType(element);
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
		] : [
			StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({
				nullable: false,
				heap: Type(storageType)
			}),
			LocalGet(iteratorLocal),
			StructGet(iteratorType, WasmGcTypePlan.iteratorPositionFieldIndex()),
			plan.arrayElementGet(element)
		]);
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
		if (arguments.length == 0) {
			var global = gc.enumCaseGlobal(typeName, constructor);
			return [
				GlobalGet(global),
				RefIsNull,
				If(null),
				I32Const(constructor),
				StructNew(plan.enumConstructorType(typeName, constructor)),
				GlobalSet(global),
				End,
				GlobalGet(global),
				LocalSet(destination)
			];
		}
		var body:Array<WasmInstruction> = [I32Const(constructor)];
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
