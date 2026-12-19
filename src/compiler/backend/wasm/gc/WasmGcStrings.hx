package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.core.InternalError;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.analysis.IrReachability;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;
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

	/** Lowers a String runtime call inline (or via shared helper when outlined), or returns UseDefault for any other call. */
	function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "__string_utf8_length") {
			if (!compiler.ir.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 1
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, Bytes)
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
			if (!compiler.ir.IrVerifier.sameType(output.type, I32)
				|| arguments.length != 2
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.IrVerifier.sameType(arguments[1].type, I32)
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
			if (!compiler.ir.IrVerifier.sameType(output.type, Bytes)
				|| arguments.length != 3
				|| !compiler.ir.IrVerifier.sameType(arguments[0].type, Bytes)
				|| !compiler.ir.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.IrVerifier.sameType(arguments[2].type, I32)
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
		body = body.concat(dynamicEnumString(valueLocal, outputLocal));
		body = body.concat([End, End]);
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
		var constructed:Map<String, Bool> = [], reflectsClasses = false;
		for (fn in program.functions) {
			if (!gc.functions.exists(fn.name))
				continue;
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.NewObject, IrOpcode.ValueInit:
						switch IrTypeTools.valueType(body.valueType(body.output(row))) {
							case Obj(nameSym): var name = nameSym.name();
								constructed.set(name, true);
							default:
						}
					case IrOpcode.Call, IrOpcode.CNativeCall:
						var sym = body.symbol(row).name;
						if (sym == "__type_class_create" || sym == "__type_class_create_empty")
							reflectsClasses = true;
					default:
				}
		}
		var classes = [
			for (object in program.objects)
				if (plan.hasObjectType(object.name)
				&& !WasmModuleSupport.isSyntheticRuntimeObject(object)
				&& (reflectsClasses || constructed.exists(object.name))) object.name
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
			for (instruction in (methodIndex == null
				? gc.stringLiteral(WasmModuleSupport.runtimeClassName(name), outputLocal) : [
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
		var read = representation.numberLocals(),
			formatter = gc.functions.get(StdlibNames.FLOAT_TEXT_FORMAT),
			int64Formatter = gc.functions.get(StdlibNames.WASM_STRINGS_INT64_TO_STRING),
			uint64Formatter = gc.functions.get(StdlibNames.WASM_STRINGS_UINT64_TO_STRING);
		var body = representation.readNumberBox(valueLocal, read.kind, read.integer, read.number);
		if (formatter != null)
			body = body.concat([
				LocalGet(read.kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(null), LocalGet(read.number),
				Call(formatter),
				LocalSet(outputLocal), End
			]);
		else
			body = body.concat([
				LocalGet(read.kind), I32Const(WasmNumberBoxes.FLOAT), I32Eq, If(null), Unreachable, End
			]);
		if (int64Formatter != null)
			body = body.concat([
				LocalGet(read.kind), I32Const(WasmNumberBoxes.INTEGER), I32Eq, If(null), LocalGet(read.integer),
				Call(int64Formatter),
				LocalSet(outputLocal), End
			]);
		if (uint64Formatter != null)
			body = body.concat([
				LocalGet(read.kind), I32Const(WasmNumberBoxes.UNSIGNED), I32Eq, If(null), LocalGet(read.integer),
				Call(uint64Formatter),
				LocalSet(outputLocal), End
			]);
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
}
