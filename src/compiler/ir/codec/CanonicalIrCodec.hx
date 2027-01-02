package compiler.ir.codec;

import std.bytes.EndOfBytes;
import compiler.core.InternalError;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrEnumCase;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrInterfaceMethod;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.Ir.IrClassIdState;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrObjectField;
import compiler.ir.Ir.IrObjectMethod;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.IrVerifier;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;

/** Stable target-neutral container for the complete verified Haxeon IR. */
class CanonicalIrCodec {
	public static inline final VERSION:Int = 39;
	static inline final MAGIC = "HIR";
	static inline final MAX_ITEMS = 0x100000;

	public static function encode(program:IrProgram):Bytes {
		IrVerifier.verify(program);
		return write(program, true);
	}

	/** The program without its functions (entry point, natives, objects, interfaces, enums, static fields), for comparing programs' tables. */
	public static function encodeTables(program:IrProgram):Bytes
		return write(program, false);

	/**
	 * The tables a whole-program walk reads (`IrWalkTables`) as the program's encoding writes them, without the entry point and the
	 * class ids: two lists of each encode the same exactly when they are the same.
	 */
	public static function encodeWalkTables(natives:Array<IrNative>, cNatives:Array<IrCNative>, objects:Array<IrObject>,
			interfaces:Array<IrInterface>, enums:Array<IrEnum>, staticFields:Array<IrStaticField>):Bytes {
		var output = new BytesWriter();
		writeNatives(output, natives);
		writeCNatives(output, cNatives);
		writeObjects(output, objects);
		writeInterfaces(output, interfaces);
		writeEnums(output, enums);
		writeStaticFields(output, staticFields);
		return output.toBytes();
	}

	/** One object as the tables write it: two objects encode the same exactly when they are the same (`IrDeclarationEquality`). */
	public static function encodeObject(object:IrObject):Bytes {
		var output = new BytesWriter();
		writeObjects(output, [object]);
		return output.toBytes();
	}

	/** The object `encodeObject` wrote. */
	public static function decodeObject(bytes:Bytes):IrObject {
		var input = new BytesReader(bytes);
		var objects = readObjects(input, bytes.length);
		if (objects.length != 1 || input.position != bytes.length)
			throw new InternalError("Invalid encoded IR object");
		return objects[0];
	}

	/** One interface as the tables write it: two encode the same exactly when they are the same (`IrDeclarationEquality`). */
	public static function encodeInterface(declaration:IrInterface):Bytes {
		var output = new BytesWriter();
		writeInterfaces(output, [declaration]);
		return output.toBytes();
	}

	/** One enum as the tables write it: two encode the same exactly when they are the same (`IrDeclarationEquality`). */
	public static function encodeEnum(declaration:IrEnum):Bytes {
		var output = new BytesWriter();
		writeEnums(output, [declaration]);
		return output.toBytes();
	}

	/** Streaming 128-bit digest of `encodeTables(program)` without allocating output byte buffers. */
	public static function digestTables(program:IrProgram):compiler.core.WideDigest {
		var output = new DigestOutput();
		writeTo(output, program, false);
		return output.finish();
	}

	static function write(program:IrProgram, withFunctions:Bool):Bytes {
		var output = new BytesWriter();
		writeTo(output, program, withFunctions);
		return output.toBytes();
	}

	static function writeTo(output:BytesWriter, program:IrProgram, withFunctions:Bool):Void {
		output.writeString(MAGIC);
		output.writeUInt8(VERSION);
		IrTypeCodec.writeString(output, program.entryPoint);
		writeNatives(output, program.natives);
		writeCNatives(output, program.cNatives);
		writeObjects(output, program.objects);
		writeInterfaces(output, program.interfaces);
		writeEnums(output, program.enums);
		writeStaticFields(output, program.staticFields);
		writeClassIds(output, program.classIds);
		if (withFunctions)
			writeFunctions(output, program.functions);
	}

	public static function decode(bytes:Bytes):IrProgram
		return read(bytes, true);

	/** The program tables `encodeTables` wrote, without functions or verification. */
	public static function decodeTables(bytes:Bytes):IrProgram
		return read(bytes, false);

	static function read(bytes:Bytes, withFunctions:Bool):IrProgram {
		var input = new BytesReader(bytes);
		try {
			if (input.readString(3) != MAGIC)
				throw new InternalError("Invalid canonical Haxeon IR");
			var version = input.readUInt8();
			if (version != VERSION)
				throw new InternalError("Unsupported canonical Haxeon IR version");
			var program = new IrProgram(IrTypeCodec.readString(input, bytes.length));
			program.natives = readNatives(input, bytes.length);
			program.cNatives = readCNatives(input, bytes.length);
			program.objects = readObjects(input, bytes.length);
			program.interfaces = readInterfaces(input, bytes.length);
			program.enums = readEnums(input, bytes.length);
			program.staticFields = readStaticFields(input, bytes.length);
			program.classIds = readClassIds(input, bytes.length);
			if (withFunctions)
				program.functions = readFunctions(input, bytes.length);
			if (input.position != bytes.length)
				throw new InternalError("Trailing canonical Haxeon IR data");
			if (withFunctions)
				IrVerifier.verify(program);
			return program;
		} catch (_:EndOfBytes) {
			throw new InternalError("Truncated canonical Haxeon IR");
		}
	}

	public static function writeNativeEntry(output:BytesWriter, native:IrNative):Void {
		IrTypeCodec.writeString(output, native.name);
		IrTypeCodec.writeString(output, native.library);
		IrTypeCodec.writeString(output, native.symbol);
		writeTypes(output, native.arguments);
		IrTypeCodec.writeType(output, native.result, 0);
		var generatedFunctionDependencies = native.generatedFunctionDependencies;
		writeCount(output, generatedFunctionDependencies == null ? 0 : generatedFunctionDependencies.length);
		if (generatedFunctionDependencies != null)
			for (functionName in generatedFunctionDependencies)
				IrTypeCodec.writeString(output, functionName);
	}

	static function writeNatives(output:BytesWriter, natives:Array<IrNative>):Void {
		writeCount(output, natives.length);
		for (native in natives)
			writeNativeEntry(output, native);
	}

	static function readNatives(input:BytesReader, limit:Int):Array<IrNative> {
		var result:Array<IrNative> = [];
		for (_ in 0...readCount(input)) {
			var name = IrTypeCodec.readString(input, limit),
				library = IrTypeCodec.readString(input, limit),
				symbol = IrTypeCodec.readString(input, limit),
				arguments = readTypes(input, limit),
				resultType = IrTypeCodec.readType(input, limit, 0),
				generatedFunctionDependencies:Array<String> = [];
			for (_ in 0...readCount(input))
				generatedFunctionDependencies.push(IrTypeCodec.readString(input, limit));
			result.push({
				name: name,
				library: library,
				symbol: symbol,
				arguments: arguments,
				result: resultType,
				generatedFunctionDependencies: generatedFunctionDependencies.length == 0
					? null : generatedFunctionDependencies
			});
		}
		return result;
	}

	public static function writeCNativeEntry(output:BytesWriter, native:IrCNative):Void {
		IrTypeCodec.writeString(output, native.name);
		IrTypeCodec.writeString(output, native.library);
		IrTypeCodec.writeString(output, native.symbol);
		IrTypeCodec.writeString(output, native.signature);
		IrTypeCodec.writeString(output, native.pointerOwnership);
		writeNullableString(output, native.pointerRelease);
		writeNullableString(output, native.pointerLength);
		output.writeUInt8(native.pointerNullable ? 1 : 0);
		output.writeUInt8(native.blocking ? 1 : 0);
		if (native.pointerSize != null)
			writeCount(output, native.pointerSize);
		else
			writeCount(output, 0);
		writeFixedLayout(output, native.fixedResult);
		writeTypes(output, native.arguments);
		writeCount(output, native.argumentModes.length);
		for (mode in native.argumentModes)
			switch mode {
				case Value:
					output.writeUInt8(0);
				case BytesInput(lengthArgument):
					output.writeUInt8(1);
					writeCount(output, lengthArgument);
				case BytesOutput(lengthArgument):
					output.writeUInt8(2);
					writeCount(output, lengthArgument);
				case Output:
					output.writeUInt8(3);
				case InputOutput:
					output.writeUInt8(4);
				case BytesInputOutput(lengthArgument):
					output.writeUInt8(5);
					writeCount(output, lengthArgument);
				case BytesSize:
					output.writeUInt8(6);
				case FixedOutput(size, alignment, pointerFree):
					output.writeUInt8(7);
					output.writeInt32(size);
					output.writeInt32(alignment);
					output.writeUInt8(pointerFree ? 1 : 0);
				case FixedInputOutput(size, alignment, pointerFree):
					output.writeUInt8(8);
					output.writeInt32(size);
					output.writeInt32(alignment);
					output.writeUInt8(pointerFree ? 1 : 0);
				case FixedInput(size, alignment, pointerFree):
					output.writeUInt8(9);
					output.writeInt32(size);
					output.writeInt32(alignment);
					output.writeUInt8(pointerFree ? 1 : 0);
				case FixedValue(size, alignment, pointerFree):
					output.writeUInt8(10);
					output.writeInt32(size);
					output.writeInt32(alignment);
					output.writeUInt8(pointerFree ? 1 : 0);
			}
		IrTypeCodec.writeType(output, native.result, 0);
	}

	static function writeCNatives(output:BytesWriter, natives:Array<IrCNative>):Void {
		writeCount(output, natives.length);
		for (native in natives)
			writeCNativeEntry(output, native);
	}

	static function readCNatives(input:BytesReader, limit:Int):Array<IrCNative> {
		var result:Array<IrCNative> = [];
		for (_ in 0...readCount(input)) {
			var name = IrTypeCodec.readString(input, limit),
				library = IrTypeCodec.readString(input, limit),
				symbol = IrTypeCodec.readString(input, limit),
				signature = IrTypeCodec.readString(input, limit),
				pointerOwnership = IrTypeCodec.readString(input, limit),
				pointerRelease = readNullableString(input, limit),
				pointerLength = readNullableString(input, limit),
				pointerNullable = input.readUInt8(),
				blocking = input.readUInt8(),
				pointerSize = readCount(input),
				fixedResult = readFixedLayout(input),
				arguments = readTypes(input, limit),
				argumentModes:Array<IrCNativeArgumentMode> = [];
			if (pointerNullable != 0 && pointerNullable != 1)
				throw new InternalError("Invalid canonical IR native nullability");
			var modeCount = readCount(input);
			if (modeCount != arguments.length)
				throw new InternalError("Canonical IR C native argument mode count does not match its signature");
			for (_ in 0...modeCount)
				argumentModes.push(switch input.readUInt8() {
					case 0: Value;
					case 1: BytesInput(readCount(input));
					case 2: BytesOutput(readCount(input));
					case 3: Output;
					case 4: InputOutput;
					case 5: BytesInputOutput(readCount(input));
					case 6: BytesSize;
					case 7: FixedOutput(input.readInt32(), input.readInt32(), readByteBool(input));
					case 8: FixedInputOutput(input.readInt32(), input.readInt32(), readByteBool(input));
					case 9: FixedInput(input.readInt32(), input.readInt32(), readByteBool(input));
					case 10: FixedValue(input.readInt32(), input.readInt32(), readByteBool(input));
					case _: throw new InternalError("Invalid canonical IR C native argument mode");
				});
			result.push({
				name: name,
				library: library,
				symbol: symbol,
				signature: signature,
				pointerOwnership: pointerOwnership,
				pointerRelease: pointerRelease,
				pointerLength: pointerLength,
				pointerNullable: pointerNullable == 1,
				pointerSize: pointerSize == 0 ? null : pointerSize,
				fixedResult: fixedResult,
				arguments: arguments,
				argumentModes: argumentModes,
				result: IrTypeCodec.readType(input, limit, 0),
				blocking: blocking == 1
			});
		}
		return result;
	}

	public static function writeObjectEntry(output:BytesWriter, object:IrObject):Void
		writeObject(output, object, object.fields);

	/** What `IrObjectTools.sameBesideFields` compares: the object as one that has no fields. */
	public static function writeObjectBesideFields(output:BytesWriter, object:IrObject):Void
		writeObject(output, object, []);

	static function writeObject(output:BytesWriter, object:IrObject, fields:Array<IrObjectField>):Void {
		IrTypeCodec.writeString(output, object.name);
		output.writeUInt8(object.isValue ? 1 : 0);
		writeNullableString(output, object.base);
		writeStrings(output, object.interfaces);
		var objectLayout = object.nativeLayout;
		output.writeUInt8(objectLayout == null ? 0 : 1);
		if (objectLayout != null) {
			IrTypeCodec.writeString(output, objectLayout.target);
			output.writeInt32(objectLayout.size);
			output.writeInt32(objectLayout.alignment);
		}
		writeCount(output, fields.length);
		for (field in fields)
			writeObjectField(output, field);
		writeCount(output, object.methods.length);
		for (method in object.methods) {
			IrTypeCodec.writeString(output, method.name);
			IrTypeCodec.writeString(output, method.functionName.name);
		}
		writeNullableString(output, object.boxedValue);
		writeNullableString(output, object.inlineEnum);
		writeNullableString(output, object.optionalComponents);
		var nullableResult = object.nullableResult;
		output.writeUInt8(nullableResult == null ? 0 : 1);
		if (nullableResult != null)
			IrTypeCodec.writeType(output, nullableResult, 0);
		writeStrings(output, object.optionalFields ?? []);
	}

	public static function writeObjectField(output:BytesWriter, field:IrObjectField):Void {
		IrTypeCodec.writeString(output, field.name);
		IrTypeCodec.writeType(output, field.type, 0);
		var fieldLayout = field.nativeLayout;
		output.writeUInt8(fieldLayout == null ? 0 : 1);
		if (fieldLayout != null) {
			output.writeInt32(fieldLayout.offset);
			output.writeInt32(fieldLayout.size);
			output.writeInt32(fieldLayout.alignment);
			output.writeUInt8(fieldLayout.signed ? 1 : 0);
			output.writeUInt8(fieldLayout.inlineRecord ? 1 : 0);
		}
		output.writeUInt8(field.nonNull == true ? 1 : 0);
	}

	static function writeObjects(output:BytesWriter, objects:Array<IrObject>):Void {
		writeCount(output, objects.length);
		for (object in objects)
			writeObjectEntry(output, object);
	}

	static function readObjects(input:BytesReader, limit:Int):Array<IrObject> {
		var result:Array<IrObject> = [];
		for (_ in 0...readCount(input)) {
			var name = IrTypeCodec.readString(input, limit),
				isValue = input.readUInt8() != 0,
				base = readNullableString(input, limit),
				interfaces = readStrings(input, limit),
				nativeLayout:Null<compiler.ir.Ir.IrObjectNativeLayout> = null;
			if (readByteBool(input))
				nativeLayout = {
					target: IrTypeCodec.readString(input, limit),
					size: input.readInt32(),
					alignment: input.readInt32()
				};
			var fields:Array<IrObjectField> = [],
				methods:Array<IrObjectMethod> = [];
			for (_ in 0...readCount(input)) {
				var fieldName = IrTypeCodec.readString(input, limit),
					fieldType = IrTypeCodec.readType(input, limit, 0),
					fieldLayout:Null<compiler.ir.Ir.IrObjectFieldNativeLayout> = null;
				if (readByteBool(input))
					fieldLayout = {
						offset: input.readInt32(),
						size: input.readInt32(),
						alignment: input.readInt32(),
						signed: readByteBool(input),
						inlineRecord: readByteBool(input)
					};
				var nonNull = readByteBool(input);
				fields.push(nonNull ? {
					name: fieldName,
					type: fieldType,
					nativeLayout: fieldLayout,
					nonNull: true
				} : {
					name: fieldName,
					type: fieldType,
					nativeLayout: fieldLayout
				});
			}
			for (_ in 0...readCount(input))
				methods.push({
					name: IrTypeCodec.readString(input, limit),
					functionName: compiler.ir.IrSymbol.of(IrTypeCodec.readString(input, limit))
				});
			var boxedValue = readNullableString(input, limit),
				inlineEnum = readNullableString(input, limit),
				optionalComponents = readNullableString(input, limit),
				nullableResult = readByteBool(input) ? IrTypeCodec.readType(input, limit, 0) : null,
				optionalFields = readStrings(input, limit);
			result.push({
				name: name,
				isValue: isValue,
				nativeLayout: nativeLayout,
				base: base,
				interfaces: interfaces,
				fields: fields,
				methods: methods,
				boxedValue: boxedValue,
				inlineEnum: inlineEnum,
				optionalComponents: optionalComponents,
				nullableResult: nullableResult,
				optionalFields: optionalFields.length == 0 ? null : optionalFields
			});
		}
		return result;
	}

	public static function writeInterfaceEntry(output:BytesWriter, interfaceDecl:IrInterface):Void {
		IrTypeCodec.writeString(output, interfaceDecl.name);
		writeStrings(output, interfaceDecl.bases);
		writeCount(output, interfaceDecl.methods.length);
		for (method in interfaceDecl.methods) {
			IrTypeCodec.writeString(output, method.name);
			writeTypes(output, method.arguments);
			IrTypeCodec.writeType(output, method.result, 0);
		}
	}

	static function writeInterfaces(output:BytesWriter, interfaces:Array<IrInterface>):Void {
		writeCount(output, interfaces.length);
		for (interfaceDecl in interfaces)
			writeInterfaceEntry(output, interfaceDecl);
	}

	static function readInterfaces(input:BytesReader, limit:Int):Array<IrInterface> {
		var result:Array<IrInterface> = [];
		for (_ in 0...readCount(input)) {
			var methods:Array<IrInterfaceMethod> = [],
				name = IrTypeCodec.readString(input, limit),
				bases = readStrings(input, limit);
			for (_ in 0...readCount(input))
				methods.push({
					name: IrTypeCodec.readString(input, limit),
					arguments: readTypes(input, limit),
					result: IrTypeCodec.readType(input, limit, 0)
				});
			result.push({name: name, bases: bases, methods: methods});
		}
		return result;
	}

	public static function writeEnumEntry(output:BytesWriter, enumDecl:IrEnum):Void {
		IrTypeCodec.writeString(output, enumDecl.name);
		output.writeUInt8(enumDecl.isRecursive == true ? 1 : 0);
		output.writeUInt8(enumDecl.inlineStorage == null ? 0 : 1);
		if (enumDecl.inlineStorage != null)
			IrTypeCodec.writeString(output, enumDecl.inlineStorage);
		output.writeUInt8(enumDecl.declaration == null ? 0 : 1);
		if (enumDecl.declaration != null)
			IrTypeCodec.writeString(output, enumDecl.declaration);
		writeCount(output, enumDecl.cases.length);
		for (constructor in enumDecl.cases) {
			IrTypeCodec.writeString(output, constructor.name);
			writeTypes(output, constructor.params);
		}
	}

	static function writeEnums(output:BytesWriter, enums:Array<IrEnum>):Void {
		writeCount(output, enums.length);
		for (enumDecl in enums)
			writeEnumEntry(output, enumDecl);
	}

	static function readEnums(input:BytesReader, limit:Int):Array<IrEnum> {
		var result:Array<IrEnum> = [];
		for (_ in 0...readCount(input)) {
			var cases:Array<IrEnumCase> = [],
				name = IrTypeCodec.readString(input, limit),
				recursive = input.readUInt8();
			if (recursive > 1)
				throw new InternalError("Invalid enum recursion flag");
			var hasStorage = input.readUInt8();
			if (hasStorage > 1)
				throw new InternalError("Invalid inline enum storage flag");
			var storage = hasStorage == 0 ? null : IrTypeCodec.readString(input, limit);
			var hasDeclaration = input.readUInt8();
			if (hasDeclaration > 1)
				throw new InternalError("Invalid enum base declaration flag");
			var declaration = hasDeclaration == 0 ? null : IrTypeCodec.readString(input, limit);
			for (_ in 0...readCount(input))
				cases.push({name: IrTypeCodec.readString(input, limit), params: readTypes(input, limit)});
			result.push({
				name: name,
				cases: cases,
				isRecursive: recursive == 1,
				inlineStorage: storage,
				declaration: declaration
			});
		}
		return result;
	}

	public static function writeStaticFieldEntry(output:BytesWriter, field:IrStaticField):Void {
		IrTypeCodec.writeString(output, field.name);
		IrTypeCodec.writeType(output, field.type, 0);
		output.writeUInt8(field.nonNull == true ? 1 : 0);
	}

	static function writeStaticFields(output:BytesWriter, fields:Array<IrStaticField>):Void {
		writeCount(output, fields.length);
		for (field in fields)
			writeStaticFieldEntry(output, field);
	}

	static function readStaticFields(input:BytesReader, limit:Int):Array<IrStaticField> {
		var result:Array<IrStaticField> = [];
		for (_ in 0...readCount(input)) {
			var name = IrTypeCodec.readString(input, limit),
				type = IrTypeCodec.readType(input, limit, 0),
				nonNull = input.readUInt8() != 0;
			result.push(nonNull ? {name: name, type: type, nonNull: true} : {name: name, type: type});
		}
		return result;
	}

	/** The class ids the backends read (`IrProgram.classIds`): sorted by name, so equal programs encode alike, then the next id and the rule. */
	static function writeClassIds(output:BytesWriter, state:IrClassIdState):Void {
		var names = [for (name in state.ids.keys()) name];
		std.Comparison.sort(names);
		writeCount(output, names.length);
		for (name in names) {
			IrTypeCodec.writeString(output, name);
			output.writeInt32(cast state.ids.get(name));
		}
		output.writeInt32(state.next);
		output.writeUInt8(state.ofProgram ? 1 : 0);
	}

	static function readClassIds(input:BytesReader, limit:Int):IrClassIdState {
		var ids:Map<String, Int> = [];
		for (_ in 0...readCount(input)) {
			var name = IrTypeCodec.readString(input, limit), id = input.readInt32();
			if (id < 0 || ids.exists(name))
				throw new InternalError("Invalid canonical Haxeon IR class id");
			ids.set(name, id);
		}
		// The tree a program numbering came from is the session's, not the program's: a decoded one is numbered again.
		var next = input.readInt32(), ofProgram = input.readUInt8() == 1;
		return {ids: ids, next: next, ofProgram: ofProgram, parents: null, subtrees: null};
	}

	static function writeFunctions(output:BytesWriter, functions:Array<IrFunction>):Void {
		writeCount(output, functions.length);
		for (fn in functions) {
			var bytes = IrBodyCodec.encode(fn);
			output.writeInt32(bytes.length);
			output.writeBytes(bytes, 0, bytes.length);
		}
	}

	static function readFunctions(input:BytesReader, limit:Int):Array<IrFunction> {
		var result:Array<IrFunction> = [];
		for (_ in 0...readCount(input)) {
			var length = input.readInt32();
			if (length < 0 || length > limit - input.position)
				throw new InternalError("Invalid canonical IR function length");
			result.push(IrBodyCodec.decode(input.readBytes(length)));
		}
		return result;
	}

	static function writeTypes(output:BytesWriter, types:Array<IrType>):Void {
		writeCount(output, types.length);
		for (type in types)
			IrTypeCodec.writeType(output, type, 0);
	}

	static function readTypes(input:BytesReader, limit:Int):Array<IrType> {
		var result:Array<IrType> = [];
		for (_ in 0...readCount(input))
			result.push(IrTypeCodec.readType(input, limit, 0));
		return result;
	}

	static function writeStrings(output:BytesWriter, values:Array<String>):Void {
		writeCount(output, values.length);
		for (value in values)
			IrTypeCodec.writeString(output, value);
	}

	static function readStrings(input:BytesReader, limit:Int):Array<String> {
		var result:Array<String> = [];
		for (_ in 0...readCount(input))
			result.push(IrTypeCodec.readString(input, limit));
		return result;
	}

	static function writeNullableString(output:BytesWriter, value:Null<String>):Void {
		output.writeUInt8(value == null ? 0 : 1);
		if (value != null)
			IrTypeCodec.writeString(output, value);
	}

	static function writeFixedLayout(output:BytesWriter, value:Null<compiler.ir.Ir.IrCNativeFixedLayout>):Void {
		output.writeUInt8(value == null ? 0 : 1);
		if (value != null) {
			output.writeInt32(value.size);
			output.writeInt32(value.alignment);
			output.writeUInt8(value.pointerFree ? 1 : 0);
		}
	}

	static function readFixedLayout(input:BytesReader):Null<compiler.ir.Ir.IrCNativeFixedLayout> {
		return switch input.readUInt8() {
			case 0: null;
			case 1: {
				size: input.readInt32(),
				alignment: input.readInt32(),
				pointerFree: readByteBool(input)
			};
			default: throw new InternalError("Invalid canonical IR fixed layout");
		};
	}

	static function readNullableString(input:BytesReader, limit:Int):Null<String> {
		return switch input.readUInt8() {
			case 0: null;
			case 1: IrTypeCodec.readString(input, limit);
			default: throw new InternalError("Invalid nullable canonical IR string");
		};
	}

	static function readByteBool(input:BytesReader):Bool {
		return switch input.readUInt8() {
			case 0: false;
			case 1: true;
			default: throw new InternalError("Invalid canonical IR boolean");
		};
	}

	public static function writeCount(output:BytesWriter, count:Int):Void {
		if (count < 0 || count > MAX_ITEMS)
			throw new InternalError("Canonical IR collection is too large");
		output.writeInt32(count);
	}

	static function readCount(input:BytesReader):Int {
		var count = input.readInt32();
		if (count < 0 || count > MAX_ITEMS)
			throw new InternalError("Invalid canonical IR collection size");
		return count;
	}
}
