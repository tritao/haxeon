package compiler.backend.wasm.gc;

import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.core.InternalError;
import compiler.ir.analysis.IrReachability;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.Ir.IrValue;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.runtime.EnumStringDescriptors;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.core.StdlibNames;
import compiler.backend.wasm.runtime.WasmUtf16Strings.Utf8String;
import compiler.backend.wasm.runtime.WasmUtf16Strings;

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

	/** Lowers a String runtime call inline, or returns UseDefault for any other call. */
	function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "__string_utf8_length") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 1
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC String UTF-8 length signature");
			return [
				LocalGet(argumentLocals[0]),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(outputLocal)
			];
		}
		// std.text.Storage reads a string at its byte offsets, which are what a TextIndex holds on Wasm (ADR 0012).
		if (name == "__string_byte_at") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 2
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC String byte signature");
			var text = argumentLocals[0], offset = argumentLocals[1];
			// -1 outside the string, which no byte is.
			return [
				LocalGet(offset),
				I32Const(0),
				I32LtS,
				LocalGet(text),
				StructGet(plan.bytesTypeIndex, 2),
				LocalGet(offset),
				I32LeS,
				I32Or,
				If(null),
				I32Const(-1),
				LocalSet(outputLocal),
				Else
			].concat(stringByteAt(text, offset)).concat([
				LocalSet(outputLocal),
				End
			]);
		}
		if (name == "__string_byte_slice") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, Bytes)
				|| arguments.length != 3
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[2].type, I32)
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC String byte slice signature");
			// A copy, as substring makes: a slice sharing the bytes would keep a long text alive for a short piece of it.
			var text = argumentLocals[0],
				start = argumentLocals[1],
				end = argumentLocals[2],
				storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
			return [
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
		}
		if (name == "__string_length") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC string length signature");
			return WasmUtf16Strings.length(utf8String(argumentLocals[0]),
				() -> representation.allocateLocal(I32),
				outputLocal);
		}
		if (name == "__string_char_code_at")
			return stringCharCodeAt(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_from_char_code")
			return stringFromCharCode(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_char_at")
			return stringCharAt(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_concat")
			return stringConcat(output, arguments, outputLocal, argumentLocals);
		if (name == "__string_equal") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC string equality signature");
			return bytesEqual(outputLocal, argumentLocals[0], argumentLocals[1]);
		}
		if (name == "__string_hash") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC string hash signature");
			return bytesHash(outputLocal, argumentLocals[0]);
		}
		if (name == "__int64_to_string") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I64: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Int64.toStr signature");
			return int64String(argumentLocals[0], outputLocal);
		}
		if (name == "__string_starts_with" || name == "__string_ends_with") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringAffix(argumentLocals[0], argumentLocals[1], outputLocal, name == "__string_ends_with");
		}
		if (name == "__string_compare_full") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC full string comparison signature");
			return stringCompare(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "__string_index_of" || name == "__string_index_of_from") {
			var expectedArguments = name == "__string_index_of" ? 2 : 3;
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != expectedArguments
				|| argumentLocals.length != expectedArguments
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			})
				|| (expectedArguments == 3 && (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})))
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringIndexOf(argumentLocals[0], argumentLocals[1],
				expectedArguments == 3 ? argumentLocals[2] : null, outputLocal);
		}
		if (name == "__string_last_index_of" || name == "__string_last_index_of_from") {
			var expectedArguments = name == "__string_last_index_of" ? 2 : 3;
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != expectedArguments
				|| argumentLocals.length != expectedArguments
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			})
				|| (expectedArguments == 3 && (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})))
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringLastIndexOf(argumentLocals[0], argumentLocals[1],
				expectedArguments == 3 ? argumentLocals[2] : null, outputLocal);
		}
		if (name == "__string_to_lower_case" || name == "__string_to_upper_case") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError('Invalid Wasm GC $name signature');
			return stringCase(argumentLocals[0], outputLocal, name == "__string_to_lower_case");
		}
		if (name == "__string_split") {
			if (!Type.enumEq(output.type, Array(Bytes))
				|| arguments.length != 2
				|| argumentLocals.length != 2
				|| (switch (arguments[0].type) {
					case Bytes: false;
					default: true;
				})
					|| (switch (arguments[1].type) {
				case Bytes: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC String.split signature");
			return stringSplit(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "__string_substring") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			})
				|| arguments.length != 3
				|| argumentLocals.length != 3
				|| (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			}))
				throw new InternalError("Invalid Wasm GC String.substring signature");
			return stringSubstring(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		return UseDefault;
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
			If(null)
		]);
		body = body.concat([
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(plan.bytesTypeIndex)}),
			LocalSet(outputLocal),
			Else
		]);
		body = body.concat(gc.stringLiteral("Object", outputLocal));
		body = body.concat(dynamicObjectString(valueLocal, outputLocal));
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
		body = body.concat(dynamicMapString(valueLocal, outputLocal));
		body = body.concat(dynamicEnumString(valueLocal, outputLocal));
		body = body.concat([End, End]);
		return body;
	}

	/**
	 * A native map prints as a map does, `[key => value, ...]` (`ValueText.ofEntries`): one loop over its entries for each
	 * map kind the program uses, each key and value boxed and printed as Dynamic.
	 */
	function dynamicMapString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var names = [for (name in plan.mapTypes.keys()) name];
		if (names.length == 0)
			return [];
		names.sort(Reflect.compare);
		var concat = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__dynamic_text_concat"),
			recursive = WasmModuleSupport.requiredFunctionIndex(gc.functions, "__std_string"),
			index = representation.allocateLocal(I32),
			shown = representation.allocateLocal(I32),
			part = representation.allocateLocal(plan.valueType(Bytes)),
			element = representation.allocateLocal(plan.valueType(Dyn)),
			body:Array<WasmInstruction> = [];
		function append():Void
			for (instruction in [LocalGet(outputLocal), LocalGet(part), Call(concat), LocalSet(outputLocal)])
				body.push(instruction);
		function appendLiteral(text:String):Void {
			for (instruction in gc.stringLiteral(text, part))
				body.push(instruction);
			append();
		}
		for (name in names) {
			var mapType = plan.mapType(name),
				map = plan.mapPlan(name);
			/** Appends the text of the entry's key (`WasmGcMaps.KEYS`) or value (`WasmGcMaps.VALUES`). */
			function appendEntryPart(field:Int, type:IrType):Void {
				var arrayType = plan.arrayType(type),
					storage = plan.arrayStorageType(type),
					stored = representation.allocateLocal(plan.valueType(type));
				for (instruction in [
					LocalGet(valueLocal),
					RefCast({nullable: false, heap: Type(mapType)}),
					StructGet(mapType, field),
					StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()),
					RefCast({nullable: false, heap: Type(storage)}),
					LocalGet(index),
					ArrayGet(storage),
					LocalSet(stored)
				])
					body.push(instruction);
				var boxed = switch representation.toDynamic(new IrValue(-1, "map-entry", type), element, stored) {
					case Handled(instructions): instructions;
					case UseDefault: throw new InternalError('Wasm GC cannot box a $name entry as Dynamic');
				};
				for (instruction in boxed.concat([LocalGet(element), Call(recursive), LocalSet(part)]))
					body.push(instruction);
				append();
			}
			for (instruction in [
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(mapType)}),
				If(null)
			])
				body.push(instruction);
			for (instruction in gc.stringLiteral("[", outputLocal))
				body.push(instruction);
			// Removed entries stay in place as tombstones: only live ones are shown.
			for (instruction in [
				I32Const(0),
				LocalSet(index),
				I32Const(0),
				LocalSet(shown),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(mapType)}),
				StructGet(mapType, WasmGcMaps.USED),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(mapType)}),
				StructGet(mapType, WasmGcMaps.LIVE),
				LocalGet(index),
				ArrayGet(plan.mapIndexTypeIndex),
				If(null),
				LocalGet(shown),
				If(null)
			])
				body.push(instruction);
			appendLiteral(", ");
			body.push(End);
			body.push(I32Const(1));
			body.push(LocalSet(shown));
			appendEntryPart(WasmGcMaps.KEYS, map.keyType);
			appendLiteral(" => ");
			appendEntryPart(WasmGcMaps.VALUES, map.valueType);
			for (instruction in [End, LocalGet(index), I32Const(1), I32Add, LocalSet(index), Br(0), End, End])
				body.push(instruction);
			appendLiteral("]");
			body.push(End);
		}
		return body;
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
			End
		];
		body = body.concat([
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
			RefCast({
				nullable: false,
				heap: Type(plan.enumRootTypeIndex)
			}),
			StructGet(plan.enumRootTypeIndex, 0),
			LocalSet(caseIndex),
			LocalGet(caseIndex),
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
		]);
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
				LocalSet(kind),
				LocalGet(kind),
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
	 * Objects print through their class's toString, or their class name without one, as on HL.
	 * Classes are tested most-derived first so exactly one toString runs.
	 */
	function dynamicObjectString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var program = plan.program,
			bases:Map<String, Null<String>> = [for (object in program.objects) object.name => object.base];
		function depth(name:String):Int {
			var base = bases.get(name);
			return base == null || !bases.exists(base) ? 0 : depth(base) + 1;
		}
		var classes = [
			for (object in program.objects)
				if (!object.isValue && plan.objectTypeIndices.exists(object.name)) object.name
		];
		classes.sort((left, right) -> depth(right) - depth(left));
		// Appended in place: the chain has an arm per class, so rebuilding the array each time is quadratic.
		var body:Array<WasmInstruction> = [];
		for (name in classes) {
			var objectType = plan.objectType(name),
				method = IrReachability.stringMethod(program, name),
				methodIndex = method == null ? null : gc.functions.get(method);
			body.push(LocalGet(valueLocal));
			body.push(RefTest({nullable: false, heap: Type(objectType)}));
			body.push(If(null));
			for (instruction in (methodIndex == null ? gc.stringLiteral(name, outputLocal) : [
				LocalGet(valueLocal),
				RefCast({nullable: false, heap: Type(objectType)}),
				Call(methodIndex),
				LocalSet(outputLocal)
			]))
				body.push(instruction);
			body.push(Else);
		}
		for (_ in classes)
			body.push(End);
		return body;
	}

	/** The text of a number, by the box reader (`WasmNumberBoxes`): an integer past the Int64 range unsigned. */
	function dynamicNumberString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var read = representation.numberLocals(), formatter = gc.functions.get(StdlibNames.FLOAT_TEXT_FORMAT);
		var body = representation.readNumberBox(valueLocal, read.kind, read.integer, read.number);
		if (formatter != null)
			body = body.concat([
				LocalGet(read.kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(null), LocalGet(read.number),
				Call(formatter),
				LocalSet(outputLocal), End
			]);
		for (unsigned in [false, true])
			body = body.concat([
				LocalGet(read.kind),
				I32Const(unsigned ? WasmNumberBoxes.UNSIGNED : WasmNumberBoxes.INTEGER),
				I32Eq,
				If(null)
			]).concat(int64String(read.integer, outputLocal, unsigned)).concat([End]);
		return body;
	}

	/**
	 * An Int64 in decimal, as `%lld` prints it, or for an `unsigned` one its bits as `%llu` does: the magnitude's digits by
	 * unsigned division from the last, then the sign. The magnitude of the minimum Int64 is 2^63, which its bits read
	 * unsigned hold.
	 */
	function int64String(valueLocal:Int, outputLocal:Int, unsigned = false):Array<WasmInstruction> {
		var magnitude = representation.allocateLocal(I64),
			negative = representation.allocateLocal(I32),
			position = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			byteArray = plan.byteArrayTypeIndex;
		function putCharacter(character:Array<WasmInstruction>):Array<WasmInstruction>
			return [LocalGet(storage), LocalGet(position)].concat(character)
				.concat([ArraySet(byteArray), LocalGet(position), I32Const(1), I32Sub, LocalSet(position)]);
		var body:Array<WasmInstruction> = (unsigned ? [I32Const(0)] : [LocalGet(valueLocal), I64Const(0),
			I64LtS]).concat([
				LocalTee(negative),
				If(I64),
				I64Const(0),
				LocalGet(valueLocal),
				I64Sub,
				Else,
				LocalGet(valueLocal),
				End,
				LocalSet(magnitude),
				I32Const(20),
				ArrayNewDefault(byteArray),
				LocalSet(storage),
				I32Const(19),
				LocalSet(position),
				Loop(null)
			]);
		body =
			body.concat(putCharacter([LocalGet(magnitude), I64Const(10), I64RemU, I32WrapI64, I32Const(48), I32Add]));
		body = body.concat([
			LocalGet(magnitude),
			I64Const(10),
			I64DivU,
			LocalTee(magnitude),
			I64Eqz,
			I32Eqz,
			BrIf(0),
			End,
			LocalGet(negative),
			If(null)
		]);
		body = body.concat(putCharacter([I32Const(45)]));
		return body.concat([
			End,
			LocalGet(storage),
			LocalGet(position),
			I32Const(1),
			I32Add,
			I32Const(19),
			LocalGet(position),
			I32Sub,
			I32Const(19),
			LocalGet(position),
			I32Sub,
			StructNew(plan.bytesTypeIndex),
			LocalSet(outputLocal)
		]);
	}

	/** String.startsWith / endsWith: a null string counts as empty, as in `native/runtime/strings.c`. */
	function stringAffix(valueLocal:Int, affixLocal:Int, outputLocal:Int, suffix:Bool):Array<WasmInstruction> {
		var valueLength = representation.allocateLocal(I32),
			affixLength = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [];
		function characterAt(stringLocal:Int, position:Array<WasmInstruction>):Array<WasmInstruction>
			return [
				LocalGet(stringLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(stringLocal),
				StructGet(plan.bytesTypeIndex, 1)
			].concat(position).concat([
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex)
			]);
		for (entry in [
			{string: valueLocal, length: valueLength},
			{string: affixLocal, length: affixLength}
		])
			body = body.concat([
				LocalGet(entry.string),
				RefIsNull,
				If(I32),
				I32Const(0),
				Else,
				LocalGet(entry.string),
				StructGet(plan.bytesTypeIndex, 2),
				End,
				LocalSet(entry.length)
			]);
		body = body.concat([I32Const(0), LocalSet(outputLocal), I32Const(0), LocalSet(index)]);
		body = body.concat(suffix ? [LocalGet(valueLength), LocalGet(affixLength), I32Sub, LocalSet(start)] : [
			I32Const(0),
			LocalSet(start)
		]);
		body = body.concat([
			LocalGet(affixLength),
			LocalGet(valueLength),
			I32LeS,
			If(null),
			I32Const(1),
			LocalSet(outputLocal),
			Block(null),
			Loop(null)
		]);
		body = body.concat([LocalGet(index), LocalGet(affixLength), I32LtS, I32Eqz, BrIf(1)]);
		body = body.concat(characterAt(valueLocal, [LocalGet(start), LocalGet(index), I32Add]));
		body = body.concat(characterAt(affixLocal, [LocalGet(index)]));
		return body.concat([
			I32Eq,
			I32Eqz,
			If(null),
			I32Const(0),
			LocalSet(outputLocal),
			Br(2),
			End,
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End,
			End
		]);
	}

	public function integerValueString(value:Int, outputLocal:Int):Array<WasmInstruction> {
		var negative = representation.allocateLocal(I32),
			position = representation.allocateLocal(I32),
			digit = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			body:Array<WasmInstruction> = [
				LocalGet(value),
				I32Const(0),
				I32LtS,
				LocalSet(negative),
				I32Const(11),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				I32Const(10),
				LocalSet(position),
				LocalGet(value),
				I32Eqz,
				If(null),
				LocalGet(storage),
				LocalGet(position),
				I32Const(48),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Sub,
				LocalSet(position),
				Else,
				Block(null),
				Loop(null),
				LocalGet(value),
				I32Eqz,
				BrIf(1),
				LocalGet(value),
				I32Const(10),
				I32RemS,
				LocalSet(digit),
				LocalGet(digit),
				I32Const(0),
				I32LtS,
				If(I32),
				I32Const(0),
				LocalGet(digit),
				I32Sub,
				Else,
				LocalGet(digit),
				End,
				I32Const(48),
				I32Add,
				LocalSet(digit),
				LocalGet(storage),
				LocalGet(position),
				LocalGet(digit),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Sub,
				LocalSet(position),
				LocalGet(value),
				I32Const(10),
				I32DivS,
				LocalSet(value),
				Br(0),
				End,
				End,
				End,
				LocalGet(negative),
				If(null),
				LocalGet(storage),
				LocalGet(position),
				I32Const(45),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Sub,
				LocalSet(position),
				End,
				LocalGet(storage),
				LocalGet(position),
				I32Const(1),
				I32Add,
				I32Const(10),
				LocalGet(position),
				I32Sub,
				I32Const(10),
				LocalGet(position),
				I32Sub,
				StructNew(plan.bytesTypeIndex),
				LocalSet(outputLocal)
			];
		return body;
	}

	function dynamicBooleanString(valueLocal:Int, outputLocal:Int):Array<WasmInstruction> {
		var boxType = plan.boxedPrimitiveType(Bool),
			body:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefTest({nullable: false, heap: Type(boxType)}),
				If(null)
			];
		body = body.concat([
			LocalGet(valueLocal),
			RefCast({nullable: false, heap: Type(boxType)}),
			StructGet(boxType, 0),
			If(null)
		]);
		body = body.concat(gc.stringLiteral("true", outputLocal));
		body = body.concat([Else]);
		body = body.concat(gc.stringLiteral("false", outputLocal));
		body = body.concat([End, End]);
		return body;
	}

	function stringCharCodeAt(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case I32: false;
			default: true;
		})
			|| arguments.length != 2
			|| argumentLocals.length != 2
			|| (switch (arguments[0].type) {
			case Bytes: false;
			default: true;
		})
			|| (switch (arguments[1].type) {
			case I32: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string charCodeAt signature");
		return WasmUtf16Strings.charCodeAt(utf8String(argumentLocals[0]),
			() -> representation.allocateLocal(I32),
			argumentLocals[1], destination);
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
	function countUnits(target:Int, ?asciiSource:Int):Array<WasmInstruction> {
		var units = representation.allocateLocal(I32),
			body = WasmUtf16Strings.count(stringByteLength(target),
				index -> stringByteAt(target, index), () -> representation.allocateLocal(I32), units);
		if (asciiSource != null)
			body = [
				LocalGet(asciiSource),
				StructGet(plan.bytesTypeIndex, 3),
				LocalGet(asciiSource),
				StructGet(plan.bytesTypeIndex, 2),
				I32Eq,
				If(null)
			].concat(stringByteLength(target)).concat([
				LocalSet(units),
				Else
			]).concat(body).concat([End]);
		return body.concat([LocalGet(target), LocalGet(units), StructSet(plan.bytesTypeIndex, 3)]);
	}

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

	function stringFromCharCode(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case Bytes: false;
			default: true;
		}) || arguments.length != 1 || argumentLocals.length != 1 || (switch (arguments[0].type) {
			case I32: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string fromCharCode signature");
		var code = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			body:Array<WasmInstruction> = [
				LocalGet(argumentLocals[0]),
				I32Const(255),
				I32And,
				LocalTee(code),
				I32Eqz,
				If(null),
				I32Const(0),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				I32Const(0),
				I32Const(0),
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination),
				Else,
				I32Const(1),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalTee(storage),
				I32Const(0),
				LocalGet(code),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(storage),
				I32Const(0),
				I32Const(1),
				I32Const(1),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination),
				End
			];
		return body;
	}

	function stringCharAt(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case Bytes: false;
			default: true;
		})
			|| arguments.length != 2
			|| argumentLocals.length != 2
			|| (switch (arguments[0].type) {
			case Bytes: false;
			default: true;
		})
			|| (switch (arguments[1].type) {
			case I32: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string charAt signature");
		var valueLocal = argumentLocals[0],
			indexLocal = argumentLocals[1],
			valueLength = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			end = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = WasmUtf16Strings.length(utf8String(valueLocal),
				() -> representation.allocateLocal(I32), valueLength)
				.concat([
					I32Const(0),
					LocalSet(start),
					I32Const(0),
					LocalSet(end),
					LocalGet(indexLocal),
					I32Const(0),
					I32LtS,
					I32Eqz,
					LocalGet(indexLocal),
					LocalGet(valueLength),
					I32LtS,
					I32And,
					If(null),
					LocalGet(indexLocal),
					LocalSet(start),
					LocalGet(indexLocal),
					I32Const(1),
					I32Add,
					LocalSet(end),
					End
				]);
		return body.concat(stringSubstring(valueLocal, start, end, destination));
	}

	function stringConcat(output:IrValue, arguments:Array<IrValue>, destination:Int,
			argumentLocals:Array<Int>):Array<WasmInstruction> {
		if ((switch (output.type) {
			case Bytes: false;
			default: true;
		})
			|| arguments.length != 2
			|| argumentLocals.length != 2
			|| (switch (arguments[0].type) {
			case Bytes: false;
			default: true;
		})
			|| (switch (arguments[1].type) {
			case Bytes: false;
			default: true;
		}))
			throw new InternalError("Invalid Wasm GC string concatenation signature");
		return concatStrings(argumentLocals[0], argumentLocals[1], destination);
	}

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
			]);
			operands = operands.concat(gc.stringLiteral("null", pair.local));
			operands.push(End);
		}
		var leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			totalLength = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.byteArrayTypeIndex)
			})),
			body:Array<WasmInstruction> = [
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
			];
		return operands.concat(body);
	}

	function stringSplit(sourceLocal:Int, separatorLocal:Int, destination:Int):Array<WasmInstruction> {
		var arrayType = plan.arrayType(Bytes),
			arrayStorage = plan.arrayStorageType(Bytes),
			sourceLength = representation.allocateLocal(I32),
			separatorLength = representation.allocateLocal(I32),
			sourceStorage = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.byteArrayTypeIndex)
			})),
			separatorStorage =
				representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			result = representation.allocateLocal(representation.valueType(Array(Bytes))),
			capacity = representation.allocateLocal(I32),
			count = representation.allocateLocal(I32),
			scan = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			separatorIndex = representation.allocateLocal(I32),
			step = representation.allocateLocal(I32),
			firstByte = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(sourceLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(sourceLength),
				LocalGet(separatorLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(separatorLength),
				LocalGet(sourceLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalSet(sourceStorage),
				LocalGet(separatorLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalSet(separatorStorage),
				LocalGet(sourceLength),
				I32Const(1),
				I32Add,
				LocalSet(capacity),
				I32Const(0),
				LocalGet(capacity),
				ArrayNewDefault(arrayStorage),
				I32Const(plan.runtimeTypeIds.id(Bytes)),
				StructNew(arrayType),
				LocalSet(result),
				I32Const(0),
				LocalSet(count),
				I32Const(0),
				LocalSet(scan),
				I32Const(0),
				LocalSet(start),
				LocalGet(separatorLength),
				I32Eqz,
				If(null),
				Block(null),
				Loop(null),
				LocalGet(scan),
				LocalGet(sourceLength),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(sourceStorage),
				LocalGet(sourceLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(scan),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalTee(firstByte),
				I32Const(240),
				I32LtS,
				I32Eqz,
				If(I32),
				I32Const(4),
				Else,
				LocalGet(firstByte),
				I32Const(224),
				I32LtS,
				I32Eqz,
				If(I32),
				I32Const(3),
				Else,
				LocalGet(firstByte),
				I32Const(192),
				I32LtS,
				I32Eqz,
				If(I32),
				I32Const(2),
				Else,
				I32Const(1),
				End,
				End,
				End,
				LocalSet(step),
				LocalGet(scan),
				LocalSet(start),
				LocalGet(scan),
				LocalGet(step),
				I32Add,
				LocalSet(scan)
			];
		appendSplitPart(body, arrayType, arrayStorage, sourceLocal, result, count, start, scan);
		body = body.concat([Br(0), End, End, Else, I32Const(0), LocalSet(scan), Block(null), Loop(null)]);
		body = body.concat([
			LocalGet(scan),
			LocalGet(separatorLength),
			I32Add,
			LocalGet(sourceLength),
			I32LeS,
			I32Eqz,
			BrIf(1),
			I32Const(0),
			LocalSet(separatorIndex),
			Block(null),
			Loop(null),
			LocalGet(separatorIndex),
			LocalGet(separatorLength),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(sourceStorage),
			LocalGet(sourceLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(scan),
			I32Add,
			LocalGet(separatorIndex),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalGet(separatorStorage),
			LocalGet(separatorLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(separatorIndex),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Eq,
			I32Eqz,
			BrIf(1),
			LocalGet(separatorIndex),
			I32Const(1),
			I32Add,
			LocalSet(separatorIndex),
			Br(0),
			End,
			End,
			LocalGet(separatorIndex),
			LocalGet(separatorLength),
			I32Eq,
			If(null)
		]);
		appendSplitPart(body, arrayType, arrayStorage, sourceLocal, result, count, start, scan);
		body = body.concat([
			LocalGet(scan),
			LocalGet(separatorLength),
			I32Add,
			LocalSet(scan),
			LocalGet(scan),
			LocalSet(start),
			Else,
			LocalGet(scan),
			I32Const(1),
			I32Add,
			LocalSet(scan),
			End,
			Br(0),
			End,
			End
		]);
		appendSplitPart(body, arrayType, arrayStorage, sourceLocal, result, count, start, sourceLength);
		body.push(End);
		body = body.concat([LocalGet(result), LocalSet(destination)]);
		return body;
	}

	function stringIndexOf(value:Int, needle:Int, start:Null<Int>, destination:Int):Array<WasmInstruction>
		return stringSearch(value, needle, start, destination, false);

	function stringLastIndexOf(value:Int, needle:Int, start:Null<Int>, destination:Int):Array<WasmInstruction>
		return stringSearch(value, needle, start, destination, true);

	function stringSearch(value:Int, needle:Int, start:Null<Int>, destination:Int,
			reverse:Bool):Array<WasmInstruction> {
		return [
			I32Const(-1),
			LocalSet(destination),
			LocalGet(value),
			RefIsNull,
			I32Eqz,
			LocalGet(needle),
			RefIsNull,
			I32Eqz,
			I32And,
			If(null)
		].concat(WasmUtf16Strings.indexOf(utf8String(value), utf8String(needle),
			() -> representation.allocateLocal(I32), start, reverse, destination))
			.concat([End]);
	}

	function stringSubstring(valueLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return WasmUtf16Strings.substring(utf8String(valueLocal), () -> representation.allocateLocal(I32),
			startArgument, endArgument, size -> [
				LocalGet(size),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage)
			],
			(sourceOffset, targetOffset, size) -> [
				LocalGet(storage),
				LocalGet(targetOffset),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(sourceOffset),
				I32Add,
				LocalGet(size),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
			], (offset, byte) -> [
				LocalGet(storage),
				LocalGet(offset),
				LocalGet(byte),
				ArraySet(plan.byteArrayTypeIndex)
			], (size, units) -> [
				LocalGet(storage),
				I32Const(0),
				LocalGet(size),
				LocalGet(units),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination)
			]);
	}

	function stringByteSubstring(valueLocal:Int, startArgument:Int, endArgument:Int,
			destination:Int):Array<WasmInstruction> {
		var valueLength = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			end = representation.allocateLocal(I32),
			length = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			body:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(valueLength),
				Else,
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(valueLength),
				End,
				LocalGet(startArgument),
				LocalSet(start),
				LocalGet(endArgument),
				LocalSet(end),
				LocalGet(start),
				I32Const(0),
				I32LtS,
				If(null),
				I32Const(0),
				LocalSet(start),
				End,
				LocalGet(end),
				LocalGet(start),
				I32LtS,
				If(null),
				LocalGet(start),
				LocalSet(end),
				End,
				LocalGet(valueLength),
				LocalGet(start),
				I32LtS,
				If(null),
				LocalGet(valueLength),
				LocalSet(start),
				End,
				LocalGet(valueLength),
				LocalGet(end),
				I32LtS,
				If(null),
				LocalGet(valueLength),
				LocalSet(end),
				End,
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
				LocalSet(length),
				LocalGet(length),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				LocalGet(length),
				I32Eqz,
				I32Eqz,
				If(null),
				LocalGet(storage),
				I32Const(0),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(start),
				I32Add,
				LocalGet(length),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				End,
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination)
			].concat(countUnits(destination, valueLocal));
		return body;
	}

	function stringCase(valueLocal:Int, destination:Int, lowercase:Bool):Array<WasmInstruction> {
		var valueLength = representation.allocateLocal(I32),
			start = representation.allocateLocal(I32),
			end = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			index = representation.allocateLocal(I32),
			code = representation.allocateLocal(I32),
			minimum = lowercase ? 65 : 97,
			maximum = lowercase ? 90 : 122,
			delta = lowercase ? 32 : -32,
			body:Array<WasmInstruction> = [
				LocalGet(valueLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(valueLength),
				Else,
				LocalGet(valueLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(valueLength),
				End,
				I32Const(0),
				LocalSet(start),
				LocalGet(valueLength),
				LocalSet(end)
			];
		body = body.concat(stringByteSubstring(valueLocal, start, end, destination));
		body = body.concat([
			LocalGet(destination),
			StructGet(plan.bytesTypeIndex, 0),
			LocalSet(storage),
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(end),
			LocalGet(index),
			I32LeS,
			BrIf(1),
			LocalGet(storage),
			LocalGet(index),
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalSet(code),
			LocalGet(code),
			I32Const(minimum),
			I32LtS,
			I32Eqz,
			LocalGet(code),
			I32Const(maximum),
			I32LeS,
			I32And,
			If(null),
			LocalGet(storage),
			LocalGet(index),
			LocalGet(code),
			I32Const(delta),
			I32Add,
			ArraySet(plan.byteArrayTypeIndex),
			End,
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End
		]);
		return body;
	}

	function appendSplitPart(body:Array<WasmInstruction>, arrayType:Int, arrayStorage:Int, sourceLocal:Int,
			resultLocal:Int, countLocal:Int, startLocal:Int, endLocal:Int):Void {
		var part = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.bytesTypeIndex)}));
		body.push(LocalGet(sourceLocal));
		body.push(StructGet(plan.bytesTypeIndex, 0));
		body.push(LocalGet(sourceLocal));
		body.push(StructGet(plan.bytesTypeIndex, 1));
		body.push(LocalGet(startLocal));
		body.push(I32Add);
		body.push(LocalGet(endLocal));
		body.push(LocalGet(startLocal));
		body.push(I32Sub);
		body.push(I32Const(0));
		body.push(StructNew(plan.bytesTypeIndex));
		body.push(LocalSet(part));
		for (instruction in countUnits(part, sourceLocal))
			body.push(instruction);
		body.push(LocalGet(resultLocal));
		body.push(StructGet(arrayType, WasmGcTypePlan.arrayDataFieldIndex()));
		body.push(RefCast({nullable: false, heap: Type(arrayStorage)}));
		body.push(LocalGet(countLocal));
		body.push(LocalGet(part));
		body.push(ArraySet(arrayStorage));
		body.push(LocalGet(resultLocal));
		body.push(LocalGet(countLocal));
		body.push(I32Const(1));
		body.push(I32Add);
		body.push(StructSet(arrayType, WasmGcTypePlan.arrayLengthFieldIndex()));
		body.push(LocalGet(countLocal));
		body.push(I32Const(1));
		body.push(I32Add);
		body.push(LocalSet(countLocal));
	}

	/** Array<String>.join; concatStrings writes null elements and a null separator as "null", as Haxe does. */
	function arrayJoinBytes(arrayLocal:Int, separatorLocal:Int, destination:Int):Array<WasmInstruction> {
		var wrapperType = plan.arrayType(Bytes),
			storageType = plan.arrayStorageType(Bytes),
			length = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			empty = representation.allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.bytesTypeIndex)
			})),
			accumulator = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.bytesTypeIndex)})),
			separator = representation.allocateLocal(representation.valueType(Bytes)),
			element = representation.allocateLocal(representation.valueType(Bytes)),
			body:Array<WasmInstruction> = [
				I32Const(0),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				I32Const(0),
				I32Const(0),
				I32Const(0),
				StructNew(plan.bytesTypeIndex),
				LocalSet(empty),
				LocalGet(empty),
				LocalSet(accumulator),
				LocalGet(separatorLocal),
				LocalSet(separator),
				LocalGet(arrayLocal),
				StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
				LocalSet(length),
				I32Const(0),
				LocalSet(index),
				Loop(null),
				LocalGet(index),
				LocalGet(length),
				I32LtS,
				If(null),
				LocalGet(index),
				I32Eqz,
				If(null),
				Else
			];
		body = body.concat(concatStrings(accumulator, separator, accumulator));
		body = body.concat([
			End,
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(storageType)}),
			LocalGet(index),
			ArrayGet(storageType),
			LocalSet(element)
		]);
		body = body.concat(concatStrings(accumulator, element, accumulator));
		body = body.concat([
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(1),
			End,
			End,
			LocalGet(accumulator),
			LocalSet(destination)
		]);
		return body;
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
			I32Const(-2128831035),
			LocalSet(output),
			LocalGet(text),
			StructGet(plan.bytesTypeIndex, 0),
			LocalSet(data),
			LocalGet(text),
			StructGet(plan.bytesTypeIndex, 1),
			LocalSet(start),
			LocalGet(text),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length),
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(output),
			LocalGet(data),
			LocalGet(start),
			LocalGet(index),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Xor,
			I32Const(16777619),
			I32Mul,
			LocalSet(output),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End,
			End
		];
	}

	function bytesEqual(output:Int, leftLocal:Int, rightLocal:Int):Array<WasmInstruction> {
		var leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(leftLength),
				Else,
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(leftLength),
				End,
				LocalGet(rightLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(rightLength),
				Else,
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(rightLength),
				End,
				I32Const(0),
				LocalSet(output),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32Eq,
				If(null),
				I32Const(1),
				LocalSet(output),
				I32Const(0),
				LocalSet(index),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(leftLength),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32Eq,
				I32Eqz,
				If(null),
				I32Const(0),
				LocalSet(output),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End,
				End
			];
		// Handle null before comparing lengths: null and "" both have length zero.
		return [
			LocalGet(leftLocal),
			RefIsNull,
			LocalGet(rightLocal),
			RefIsNull,
			I32Or,
			If(null),
			LocalGet(leftLocal),
			RefIsNull,
			LocalGet(rightLocal),
			RefIsNull,
			I32And,
			LocalSet(output),
			Else
		].concat(body).concat([End]);
	}

	function stringCompare(leftLocal:Int, rightLocal:Int, destination:Int):Array<WasmInstruction> {
		var leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			commonLength = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			leftByte = representation.allocateLocal(I32),
			rightByte = representation.allocateLocal(I32),
			result = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				RefIsNull,
				If(null),
				LocalGet(rightLocal),
				RefIsNull,
				If(null),
				I32Const(0),
				LocalSet(destination),
				Else,
				I32Const(-1),
				LocalSet(destination),
				End,
				Else,
				LocalGet(rightLocal),
				RefIsNull,
				If(null),
				I32Const(1),
				LocalSet(destination),
				Else,
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(rightLength),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32LtS,
				If(I32),
				LocalGet(leftLength),
				Else,
				LocalGet(rightLength),
				End,
				LocalSet(commonLength),
				I32Const(0),
				LocalSet(index),
				I32Const(0),
				LocalSet(result),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(commonLength),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalSet(leftByte),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalSet(rightByte),
				LocalGet(leftByte),
				LocalGet(rightByte),
				I32LtS,
				If(null),
				I32Const(-1),
				LocalSet(result),
				Br(2),
				End,
				LocalGet(rightByte),
				LocalGet(leftByte),
				I32LtS,
				If(null),
				I32Const(1),
				LocalSet(result),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End,
				LocalGet(result),
				I32Eqz,
				If(null),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32LtS,
				If(I32),
				I32Const(-1),
				Else,
				LocalGet(rightLength),
				LocalGet(leftLength),
				I32LtS,
				If(I32),
				I32Const(1),
				Else,
				I32Const(0),
				End,
				End,
				LocalSet(result),
				End,
				LocalGet(result),
				LocalSet(destination),
				End,
				End
			];
		return body;
	}
}
