package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmRuntimeSupport;
import compiler.backend.wasm.WasmStringSupport;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.runtime.WasmUtf16Strings.Utf8String;
import compiler.backend.wasm.runtime.WasmUtf16Strings;
import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
import compiler.ir.analysis.IrReachability;

/** Wasm GC strings: string runtime calls and Std.string conversion, for WasmGcRepresentation. */
@:allow(compiler.backend.wasm.gc.WasmGcAggregates)
@:allow(compiler.backend.wasm.gc.WasmGcBytes)
@:allow(compiler.backend.wasm.gc.WasmGcRepresentation)
class WasmGcStrings {
	final representation:WasmGcRepresentation;
	final gc:WasmGcContext;
	final plan:WasmGcTypePlan;

	public function new(representation:WasmGcRepresentation) {
		this.representation = representation;
		gc = representation.gc;
		plan = representation.plan;
	}

	/** Lowers a String runtime call inline (or via shared helper when outlined), or returns UseDefault for any other call. */
	function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		return switch name {
			case "__string_utf8_length":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [Bytes],
					"Invalid Wasm GC String UTF-8 length signature");
				[
					LocalGet(argumentLocals[0]),
					StructGet(plan.bytesTypeIndex, 2),
					LocalSet(outputLocal)
				];
			// std.text.Storage reads a string at its byte offsets, which are what a TextIndex holds on Wasm (ADR 0012).
			case "__string_byte_at":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [Bytes, I32],
					"Invalid Wasm GC String byte signature");
				// -1 outside the string, which no byte is.
				WasmStringSupport.emitStringByteAt(argumentLocals[1], stringByteLength(argumentLocals[0]),
					stringByteAt(argumentLocals[0], argumentLocals[1]), outputLocal);
			case "__string_byte_slice":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Bytes, [Bytes, I32, I32],
					"Invalid Wasm GC String byte slice signature");
				// A copy, as substring makes: a slice sharing the bytes would keep a long text alive for a short piece of it.
				var text = argumentLocals[0],
					start = argumentLocals[1],
					end = argumentLocals[2],
					storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
				[
					LocalGet(end),
					LocalGet(start),
					I32Sub,
					ArrayNewDefault(plan.byteArrayTypeIndex),
					LocalSet(storage),
					LocalGet(storage),
					I32Const(0),
					LocalGet(text),
					StructGet(plan.bytesTypeIndex, 0),
					LocalGet(text),
					StructGet(plan.bytesTypeIndex, 1),
					LocalGet(start),
					I32Add,
					LocalGet(end),
					LocalGet(start),
					I32Sub,
					ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
					LocalGet(storage),
					I32Const(0),
					LocalGet(end),
					LocalGet(start),
					I32Sub,
					I32Const(0),
					StructNew(plan.bytesTypeIndex),
					LocalSet(outputLocal)
				].concat(countUnits(outputLocal, text));
			case "__string_length":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [Bytes],
					"Invalid Wasm GC string length signature");
				WasmUtf16Strings.length(utf8String(argumentLocals[0]),
					() -> representation.allocateLocal(I32), outputLocal);
			case "__string_char_code_at":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [Bytes, I32],
					"Invalid Wasm GC string charCodeAt signature");
				WasmUtf16Strings.charCodeAt(utf8String(argumentLocals[0]),
					() -> representation.allocateLocal(I32), argumentLocals[1], outputLocal);
			case "__string_concat":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Bytes, [Bytes, Bytes],
					"Invalid Wasm GC string concatenation signature");
				concatStrings(argumentLocals[0], argumentLocals[1], outputLocal);
			case "__string_equal":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Bool, [Bytes, Bytes],
					"Invalid Wasm GC string equality signature");
				bytesEqual(outputLocal, argumentLocals[0], argumentLocals[1]);
			case "__string_hash":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [Bytes],
					"Invalid Wasm GC string hash signature");
				bytesHash(outputLocal, argumentLocals[0]);
			default: UseDefault;
		};
	}

	/** Shared concatenation for enum stringification, kept outside each constructor arm. */
	public function enumStringConcatBody(left:Int, right:Int, destination:Int):Array<WasmInstruction>
		return concatStrings(left, right, destination);

	/** Read a field through its existing constructor type; formatting stays in the shared helper. */
	public function enumStringAccessorBody(typeName:String, constructor:Int,
			fields:Array<IrType>):Array<WasmInstruction> {
		var constructorType = plan.enumConstructorType(typeName, constructor),
			result = representation.allocateLocal(plan.valueType(Dyn));
		var body:Array<WasmInstruction> = [];
		for (index in 0...fields.length) {
			var type = fields[index],
				field = representation.allocateLocal(plan.valueType(type));
			body = body.concat([
				LocalGet(1),
				I32Const(index),
				I32Eq,
				If(null),
				LocalGet(0),
				RefCast({nullable: false, heap: Type(constructorType)}),
				StructGet(constructorType, plan.enumFieldIndex(typeName, constructor, index)),
				LocalSet(field)
			]);
			switch type {
				case EnumTag(_):
					body = body.concat([LocalGet(field), StructNew(plan.boxedPrimitiveType(I32)), LocalSet(result)]);
				case Nullable(_):
					body = body.concat([LocalGet(field), LocalSet(result)]);
				default:
					switch representation.toDynamic(new IrValue(-1, "enumField", type), result, field) {
						case Handled(instructions): body = body.concat(instructions);
						case UseDefault: throw new InternalError('Cannot read enum string field $type');
					}
			}
			body = body.concat([LocalGet(result), Return, End]);
		}
		body = body.concat([RefNull(Any), Return]);
		return body;
	}

	function enumStringDataGet():WasmInstruction {
		var table = gc.enumStringTable;
		if (table == null)
			throw new InternalError("Missing GC enum string table");
		return table.narrow ? ArrayGetUnsigned(table.dataTypeIndex) : ArrayGet(table.dataTypeIndex);
	}

	/** Lazily materialize and cache one name from the shared passive enum string table. */
	public function enumStringNameBody(name:Int, result:Int):Array<WasmInstruction> {
		var table = gc.enumStringTable;
		if (table == null)
			throw new InternalError("Missing GC enum string table");
		var position = representation.allocateLocal(I32),
			length = representation.allocateLocal(I32),
			getData = enumStringDataGet();
		return [
			GlobalGet(table.cacheGlobal),
			LocalGet(name),
			ArrayGet(table.cacheTypeIndex),
			LocalTee(result),
			RefIsNull,
			If(null),
			GlobalGet(table.dataGlobal),
			I32Const(3),
			getData,
			LocalGet(name),
			I32Const(2),
			I32Mul,
			I32Add,
			LocalSet(position),
			GlobalGet(table.dataGlobal),
			LocalGet(position),
			getData,
			GlobalGet(table.dataGlobal),
			LocalGet(position),
			I32Const(1),
			I32Add,
			getData,
			LocalTee(length),
			ArrayNewData(plan.byteArrayTypeIndex, table.segment),
			I32Const(0),
			LocalGet(length),
			I32Const(0),
			StructNew(plan.bytesTypeIndex),
			LocalSet(result)
		].concat(countUnits(result)).concat([
			GlobalGet(table.cacheGlobal),
			LocalGet(name),
			LocalGet(result),
			ArraySet(table.cacheTypeIndex),
			End
		]);
	}

	/** The body of the module's shared Std.string(Dynamic) function. */
	public function stdStringBody(valueLocal:Int, outputLocal:Int):Array<WasmInstruction>
		return dynamicString(valueLocal, outputLocal);

	function dynamicString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			RefNull(Type(plan.bytesTypeIndex)),
			LocalSet(outputLocal),
			LocalGet(valueLocal),
			RefIsNull,
			If(null)
		];
		body = body.concat(gc.stringLiteral("null", outputLocal));
		body = body.concat([
			Else,
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			If(null),
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			LocalSet(outputLocal),
			Else
		]);
		body = body.concat(gc.stringLiteral("Object", outputLocal));
		var root = plan.objectRootTypeIndex;
		if (root >= 0)
			body = body.concat([LocalGet(valueLocal), RefTest({nullable: false, heap: Type(root)}), If(null)])
				.concat(dynamicObjectString(valueLocal, outputLocal))
				.concat([Else]);
		body = body.concat(dynamicNumberString(valueLocal, outputLocal));
		body = body.concat(dynamicBooleanString(valueLocal, outputLocal));
		// Std.string handles arrays in shared Haxeon source; use the same path for nested payloads.
		var arrayString = gc.functions.get(StdlibNames.VALUE_TEXT_OF_ARRAY),
			elements = plan.arrayElementTypes();
		if (arrayString != null && elements.length > 0) {
			var arrayType = plan.arrayType(elements[0]);
			body = body.concat([
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(arrayType)}),
				If(null),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(arrayType)}),
				Call(arrayString),
				LocalSet(outputLocal),
				End
			]);
		}
		body = body.concat(dynamicEnumString(valueLocal, outputLocal));
		if (root >= 0)
			body.push(End);
		return body.concat([End, End]);
	}

	/** One formatter reads constructor metadata and calls a typed field accessor. */
	function dynamicEnumString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var table = gc.enumStringTable;
		if (table == null)
			return [];
		var data = table.dataTypeIndex,
			getData = enumStringDataGet(),
			name = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__haxeon_enum_string_name"),
			row = representation.allocateLocal(I32),
			remaining = representation.allocateLocal(I32),
			caseIndex = representation.allocateLocal(I32),
			cursor = representation.allocateLocal(I32),
			accessor = representation.allocateLocal(I32),
			field = representation.allocateLocal(I32),
			count = representation.allocateLocal(I32),
			kind = representation.allocateLocal(I32),
			tag = representation.allocateLocal(I32),
			dynamicValue = representation.allocateLocal(plan.valueType(Dyn)),
			part = representation.allocateLocal(plan.valueType(Bytes));
		var matcherType = gc.module.typeIndex(plan.wasmFunctionType([Dyn], Bool));
		var body:Array<WasmInstruction> = [
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(plan.enumRootTypeIndex)}),
			If(null),
			GlobalGet(table.dataGlobal),
			RefIsNull,
			If(null),
			I32Const(0),
			I32Const(table.words),
			ArrayNewData(data, table.segment),
			GlobalSet(table.dataGlobal),
			End,
			GlobalGet(table.dataGlobal),
			I32Const(0),
			getData,
			LocalSet(remaining),
			I32Const(4),
			LocalSet(row),
			Block(null),
			Loop(null),
			LocalGet(remaining),
			I32Eqz,
			If(null),
			I32Const(-1),
			LocalSet(row),
			Br(2),
			End,
			LocalGet(valueLocal),
			GlobalGet(table.dataGlobal),
			LocalGet(row),
			getData,
			CallIndirect(matcherType),
			BrIf(1),
			LocalGet(row),
			I32Const(3),
			I32Add,
			LocalSet(row),
			LocalGet(remaining),
			I32Const(1),
			I32Sub,
			LocalSet(remaining),
			Br(0),
			End,
			End,
			LocalGet(row),
			I32Const(0),
			I32LtS,
			I32Eqz,
			If(null),
			GlobalGet(table.cacheGlobal),
			RefIsNull,
			If(null),
			I32Const(table.names),
			ArrayNewDefault(table.cacheTypeIndex),
			GlobalSet(table.cacheGlobal),
			End,
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(plan.enumRootTypeIndex)}),
			StructGet(plan.enumRootTypeIndex, 0),
			LocalTee(caseIndex),
			I32Const(0),
			I32LtS,
			I32Eqz,
			LocalGet(caseIndex),
			GlobalGet(table.dataGlobal),
			LocalGet(row),
			I32Const(1),
			I32Add,
			getData,
			I32LtS,
			I32And,
			If(null),
			GlobalGet(table.dataGlobal),
			LocalGet(row),
			I32Const(2),
			I32Add,
			getData,
			LocalGet(caseIndex),
			I32Const(3),
			I32Mul,
			I32Add,
			LocalSet(cursor),
			GlobalGet(table.dataGlobal),
			LocalGet(cursor),
			getData,
			Call(name),
			LocalSet(outputLocal)
		];
		if ((gc.enumStringDescriptors != null && gc.enumStringDescriptors.hasPayload)) {
			var concat = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__dynamic_text_concat"),
				recursive = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__std_string"),
				accessorType = gc.module.typeIndex(plan.wasmFunctionType([Dyn, I32], Dyn));
			body = body.concat([
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(2),
				I32Add,
				getData,
				LocalSet(accessor),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(1),
				I32Add,
				getData,
				LocalTee(cursor),
				I32Eqz,
				I32Eqz,
				If(null),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				getData,
				LocalSet(count),
				LocalGet(cursor),
				I32Const(1),
				I32Add,
				LocalSet(cursor),
				I32Const(0),
				LocalSet(field),
				Block(null),
				Loop(null),
				LocalGet(field),
				LocalGet(count),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(field),
				If(null)
			]);
			body = body.concat(gc.stringLiteral(",", part));
			body = body.concat([
				LocalGet(outputLocal),
				LocalGet(part),
				Call(concat),
				LocalSet(outputLocal),
				End,
				LocalGet(valueLocal),
				LocalGet(field),
				LocalGet(accessor),
				CallIndirect(accessorType),
				LocalSet(dynamicValue),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				getData,
				LocalTee(kind),
				I32Const(EnumStringDescriptors.TAG),
				I32Eq,
				If(null)
			]);
			body = body.concat(gc.stringLiteral("null", part));
			body = body.concat([
				LocalGet(dynamicValue),
				RefCast({nullable: false, heap: Type(plan.boxedPrimitiveType(I32))}),
				StructGet(plan.boxedPrimitiveType(I32), 0),
				LocalSet(tag),
				I32Const(0),
				LocalGet(tag),
				I32LtS,
				LocalGet(tag),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(1),
				I32Add,
				getData,
				I32LeS,
				I32And,
				If(null),
				GlobalGet(table.dataGlobal),
				GlobalGet(table.dataGlobal),
				LocalGet(cursor),
				I32Const(2),
				I32Add,
				getData,
				LocalGet(tag),
				I32Const(1),
				I32Sub,
				I32Add,
				getData,
				Call(name),
				LocalSet(part),
				End,
				Else,
				LocalGet(dynamicValue),
				Call(recursive),
				LocalSet(part),
				End,
				LocalGet(outputLocal),
				LocalGet(part),
				Call(concat),
				LocalSet(outputLocal),
				LocalGet(cursor),
				I32Const(3),
				I32Add,
				LocalSet(cursor),
				LocalGet(field),
				I32Const(1),
				I32Add,
				LocalSet(field),
				Br(0),
				End,
				End
			]);
			body = body.concat(gc.stringLiteral(")", part));
			body = body.concat([LocalGet(outputLocal), LocalGet(part), Call(concat), LocalSet(outputLocal), End]);
		}
		return body.concat([End, End, End]);
	}

	/**
	 * Objects print through their class's toString, or their class name without one, as on HL. Distinct `toString`
	 * methods are dispatched once via a compact jump table over dense class ids; classes without `toString` read their
	 * name in O(1) from the shared passive class-name table (`WasmGcContext.emitClassNameLookup`), and structs without
	 * class ids use a sorted binary-search name table so `__std_string` stays O(distinct toString methods) in code size.
	 */
	function dynamicObjectString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var program = plan.program,
			live = WasmRuntimeSupport.collectLiveRuntimeTypes(program, fn -> gc.functions.exists(fn.name)),
			classIds = program.classIds.ids,
			count = plan.runtimeTypeIds.classHashes.length,
			root = plan.objectRootTypeIndex,
			typeIdLocal = representation.allocateLocal(I32),
			classIdLocal = representation.allocateLocal(I32),
			entryLocal = representation.allocateLocal(I32);
		var receiverClassOfMethod:Map<Int, String> = [];
		for (fn in program.functions)
			if (fn.arguments.length >= 1) {
				var fnIndex = gc.functions.get(fn.name);
				if (fnIndex != null)
					switch fn.arguments[0].type {
						case Obj(nameSym): receiverClassOfMethod.set(fnIndex, nameSym.name());
						default:
					}
			}
		var liveClass:Map<String, Bool> = [],
			toStringOfClass:Map<String, Int> = [],
			testedToString:Array<{name:String, methodIndex:Int, isValue:Bool}> = [],
			sparseNames:Array<{id:Int, name:String}> = [],
			testedPlain:Array<String> = [];
		for (object in program.objects) {
			var name = object.name;
			if (!plan.hasObjectType(name) || WasmModuleSupport.isSyntheticRuntimeObject(object)
				|| !(live.reflects || live.objects.exists(name)))
				continue;
			var method = IrReachability.stringMethod(program, name),
				methodIndex = method == null ? null : gc.functions.get(method);
			if (classIds.exists(name)) {
				liveClass.set(name, true);
				if (methodIndex != null)
					toStringOfClass.set(name, methodIndex);
			} else if (methodIndex != null) {
				testedToString.push({name: name, methodIndex: methodIndex, isValue: object.isValue});
			} else if (object.isValue) {
				sparseNames.push({
					id: plan.runtimeTypeIds.id(Obj(compiler.core.Symbol.SymbolTable.intern(name))),
					name: WasmModuleSupport.runtimeClassName(name)
				});
			} else {
				testedPlain.push(name);
			}
		}
		var bases:Map<String, Null<String>> = [for (object in program.objects) object.name => object.base];
		var arms:Array<Array<WasmInstruction>> = [],
			armByMethod:Map<Int, Int> = [],
			idToArm:Map<Int, Int> = [],
			minId = count,
			maxId = -1;
		for (name => id in classIds) {
			if (id < 0 || id >= count)
				continue;
			// A class left out above prints as its nearest superclass that is live.
			var printed:Null<String> = name;
			while (printed != null && !liveClass.exists(printed))
				printed = bases.get(printed);
			if (printed == null)
				continue;
			var methodIndex = toStringOfClass.get(printed);
			if (methodIndex == null)
				continue;
			var castClass = receiverClassOfMethod.get(methodIndex);
			var arm:Int;
			if (castClass != null && plan.hasObjectType(castClass)) {
				var existing = armByMethod.get(methodIndex);
				if (existing != null)
					arm = existing;
				else {
					arm = arms.length;
					armByMethod.set(methodIndex, arm);
					arms.push([
						LocalGet(valueLocal),
						RefCast({nullable: false, heap: Type(plan.objectType(castClass))}),
						Call(methodIndex),
						LocalSet(outputLocal)
					]);
				}
			} else {
				arm = arms.length;
				arms.push([
					LocalGet(valueLocal),
					RefCast({nullable: false, heap: Type(plan.objectType(printed))}),
					Call(methodIndex),
					LocalSet(outputLocal)
				]);
			}
			idToArm.set(id, arm);
			if (id < minId)
				minId = id;
			if (id > maxId)
				maxId = id;
		}
		var body:Array<WasmInstruction> = [
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(root)}),
			StructGet(root, 0),
			LocalTee(typeIdLocal),
			I32Const(compiler.backend.wasm.WasmTypeIdPlan.CLASS_BASE),
			I32Sub,
			LocalSet(classIdLocal)
		];
		var fallbackCode:Array<WasmInstruction> = gc.emitClassNameLookup(classIdLocal, entryLocal, outputLocal);
		if (testedToString.length > 0) {
			var depth = WasmRuntimeSupport.objectInheritanceDepth(program);
			var nonValueToString = [for (e in testedToString) if (!e.isValue) e];
			nonValueToString.sort((left, right) -> depth(right.name) - depth(left.name));
			for (entry in testedToString)
				if (entry.isValue) {
					fallbackCode.push(LocalGet(typeIdLocal));
					fallbackCode.push(I32Const(plan.runtimeTypeIds
						.id(Obj(compiler.core.Symbol.SymbolTable.intern(entry.name)))));
					fallbackCode.push(I32Eq);
					fallbackCode.push(If(null));
					fallbackCode.push(LocalGet(valueLocal));
					fallbackCode.push(RefCast({nullable: false, heap: Type(plan.objectType(entry.name))}));
					fallbackCode.push(Call(entry.methodIndex));
					fallbackCode.push(LocalSet(outputLocal));
					fallbackCode.push(End);
				}
			if (nonValueToString.length > 0) {
				for (entry in nonValueToString) {
					fallbackCode.push(LocalGet(valueLocal));
					fallbackCode.push(RefTest({nullable: false, heap: Type(plan.objectType(entry.name))}));
					fallbackCode.push(If(null));
					fallbackCode.push(LocalGet(valueLocal));
					fallbackCode.push(RefCast({nullable: false, heap: Type(plan.objectType(entry.name))}));
					fallbackCode.push(Call(entry.methodIndex));
					fallbackCode.push(LocalSet(outputLocal));
					fallbackCode.push(Else);
				}
				for (_ in nonValueToString)
					fallbackCode.push(End);
			}
		}
		for (ins in gc.emitSparseObjectNameLookup(typeIdLocal, sparseNames, representation.allocateLocal, outputLocal))
			fallbackCode.push(ins);
		for (ins in testedObjectString(testedPlain, valueLocal, outputLocal))
			fallbackCode.push(ins);
		if (arms.length == 0) {
			for (ins in fallbackCode)
				body.push(ins);
			return body;
		}
		var span = maxId - minId + 1,
			other = arms.length,
			targets = [for (i in 0...span) idToArm.get(minId + i) ?? other];
		for (_ in 0...arms.length + 2)
			body.push(Block(null));
		body.push(LocalGet(classIdLocal));
		if (minId != 0) {
			body.push(I32Const(minId));
			body.push(I32Sub);
		}
		body.push(BrTable(targets, other));
		body.push(End);
		for (index in 0...arms.length) {
			for (instruction in arms[index])
				body.push(instruction);
			body.push(Br(arms.length - index));
			body.push(End);
		}
		for (ins in fallbackCode)
			body.push(ins);
		body.push(End);
		return body;
	}

	/** The text of an object of one of `classes`, tested most-derived first so exactly one toString runs. */
	function testedObjectString(classes:Array<String>, valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var depth = WasmRuntimeSupport.objectInheritanceDepth(plan.program);
		classes.sort((left, right) -> depth(right) - depth(left));
		var body:Array<WasmInstruction> = [];
		for (name in classes) {
			body.push(LocalGet(valueLocal));
			body.push(RefTest({nullable: false, heap: Type(plan.objectType(name))}));
			body.push(If(null));
			for (instruction in classString(name, valueLocal, outputLocal))
				body.push(instruction);
			body.push(Else);
		}
		for (_ in classes)
			body.push(End);
		return body;
	}

	/** Sets `outputLocal` to the text of the object of class `name` in `valueLocal`. */
	function classString(name:String, valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var method = IrReachability.stringMethod(plan.program, name),
			methodIndex = method == null ? null : gc.functions.get(method);
		return methodIndex == null ? gc.stringLiteral(WasmModuleSupport.runtimeClassName(name), outputLocal) : [
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(plan.objectType(name))}),
			Call(methodIndex),
			LocalSet(outputLocal)
		];
	}

	/** The text of a number, by the box reader (`WasmNumberBoxes`): an integer past the Int64 range unsigned. */
	function dynamicNumberString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var read = representation.numberLocals();
		return representation.readNumberBox(valueLocal, read.kind, read.integer, read.number)
			.concat(WasmStringSupport.emitNumberBoxString(read.kind, read.integer, read.number,
			gc.functions.get(StdlibNames.FLOAT_TEXT_FORMAT),
			gc.functions.get(StdlibNames.WASM_STRINGS_INT64_TO_STRING),
			gc.functions.get(StdlibNames.WASM_STRINGS_UINT64_TO_STRING), outputLocal));
	}

	function dynamicBooleanString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var boxType = plan.boxedPrimitiveType(Bool);
		return [
			LocalGet(valueLocal),
			RefTest({nullable: false, heap: Type(boxType)}),
			If(null),
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(boxType)}),
			StructGet(boxType, 0),
			If(null)
		].concat(gc.stringLiteral("true", outputLocal))
			.concat([Else])
			.concat(gc.stringLiteral("false", outputLocal))
			.concat([End, End]);
	}

	/** The string in local `source` for WasmUtf16Strings, with the count of UTF-16 units its last field holds. */
	function utf8String(source:Int):Utf8String
		return {
			byteLength: stringByteLength(source),
			byteAt: index -> stringByteAt(source, index),
			units: [LocalGet(source), StructGet(plan.bytesTypeIndex, 3)]
		};

	/**
	 * Sets the count of UTF-16 units of the string just made in local `target`: its byte length when it is part of
	 * `asciiSource` and that string is ASCII, else counted from its bytes.
	 */
	function countUnits(target:Int, ?asciiSource:Int):Array<WasmInstruction>
		return WasmStringSupport.countUnits(target, stringByteLength,
			s -> [LocalGet(s), StructGet(plan.bytesTypeIndex, 3)], stringByteAt,
			(t, units) -> [LocalGet(t), LocalGet(units), StructSet(plan.bytesTypeIndex, 3)],
			() -> representation.allocateLocal(I32), asciiSource);

	function stringByteLength(source:Int):Array<WasmInstruction>
		return [LocalGet(source), StructGet(plan.bytesTypeIndex, 2)];

	function stringByteAt(source:Int, index:Int):Array<WasmInstruction>
		return [
			LocalGet(source),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(source),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(index),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex)
		];

	/** Concatenates two strings; a null operand is written as "null", as Haxe does. The operand locals are left as they are. */
	function concatStrings(leftOperand:Int, rightOperand:Int, destination:Int):Array<WasmInstruction> {
		var leftLocal = representation.allocateLocal(Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})),
			rightLocal = representation.allocateLocal(Ref({nullable: true, heap: Type(plan.bytesTypeIndex)})),
			operands:Array<WasmInstruction> = [];
		for (pair in [
			{operand: leftOperand, local: leftLocal},
			{operand: rightOperand, local: rightLocal}
		]) {
			operands = operands.concat([
				LocalGet(pair.operand),
				LocalSet(pair.local),
				LocalGet(pair.local),
				RefIsNull,
				If(null)
			]).concat(gc.stringLiteral("null", pair.local)).concat([End]);
		}
		var leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			totalLength = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.byteArrayTypeIndex)
			}));
		return operands.concat([
			LocalGet(leftLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(leftLength),
			LocalGet(rightLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(rightLength),
			LocalGet(leftLength),
			LocalGet(rightLength),
			I32Add,
			LocalTee(totalLength),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(leftLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(leftLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(leftLength),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			LocalGet(leftLength),
			LocalGet(rightLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(rightLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(rightLength),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(totalLength),
			LocalGet(leftLocal),
			StructGet(plan.bytesTypeIndex, 3),
			LocalGet(rightLocal),
			StructGet(plan.bytesTypeIndex, 3),
			I32Add,
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		]);
	}

	/** `__string_hash`: FNV-1a over the text's UTF-8 bytes, 0 for null. */
	function bytesHash(output:Int, text:Int):Array<WasmInstruction> {
		var data = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			start = representation.allocateLocal(I32),
			length = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32);
		return [
			I32Const(0),
			LocalSet(output),
			LocalGet(text),
			RefIsNull,
			I32Eqz,
			If(null),
			LocalGet(text),
			StructGet(plan.bytesTypeIndex, 0),
			LocalSet(data),
			LocalGet(text),
			StructGet(plan.bytesTypeIndex, 1),
			LocalSet(start),
			LocalGet(text),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length)
		].concat(WasmRuntimeSupport.emitFnv1aLoop(output, index, length, idx -> [
			LocalGet(data),
			LocalGet(start),
			LocalGet(idx),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex)
		])).concat([End]);
	}

	function bytesEqual(output:Int, leftLocal:Int, rightLocal:Int):Array<WasmInstruction> {
		var leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32);
		return WasmStringSupport.emitStringEqual(leftLocal, rightLocal, leftLength, rightLength, index, output,
			l -> [LocalGet(l), RefIsNull], stringByteLength, stringByteAt);
	}
}
