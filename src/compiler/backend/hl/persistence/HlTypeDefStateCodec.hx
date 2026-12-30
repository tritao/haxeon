package compiler.backend.hl.persistence;

import compiler.backend.hl.HlCode.HlEnumConstructor;
import compiler.backend.hl.HlCode.HlObjectField;
import compiler.backend.hl.HlCode.HlObjectMethod;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlCode.HlVirtualField;
import compiler.backend.hl.HlType;
import compiler.core.InternalError;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;

/** Explicit persistence for the complete HashLink type-definition table. */
class HlTypeDefStateCodec {
	static inline final MAX_ITEMS = 0x100000;

	public static function encode(types:Array<HlTypeDef>):Bytes {
		var output = new BytesWriter();
		output.writeString("HTD");
		output.writeUInt8(3);
		writeList(output, types);
		return output.toBytes();
	}

	public static function decode(bytes:Bytes, stringCount:Int, globalCount:Int):Array<HlTypeDef> {
		var input = new BytesReader(bytes);
		try {
			if (input.readString(3) != "HTD" || input.readUInt8() != 3)
				throw new InternalError("Invalid HashLink type state");
			var result = readList(input, stringCount, globalCount);
			if (input.position != bytes.length)
				throw new InternalError("Trailing HashLink type state data");
			validateReferences(result, stringCount, globalCount);
			return result;
		} catch (_:EndOfBytes)
			throw new InternalError("Truncated HashLink type state");
	}

	static function writeList(output:BytesWriter, types:Array<HlTypeDef>):Void {
		if (types.length > MAX_ITEMS)
			throw new InternalError("Too many HashLink types");
		output.writeInt32(types.length);
		for (type in types)
			switch type {
				case EnumTag(boxedType, cacheGlobals):
					output.writeUInt8(8);
					output.writeInt32(boxedType);
					writeInts(output, cacheGlobals);
				case Simple(kind):
					output.writeUInt8(0);
					output.writeUInt8(kind);
				case Flavored(kind, value):
					output.writeUInt8(10);
					output.writeUInt8(kind);
					output.writeUInt8(value);
				case Parameterized(kind, parameter):
					output.writeUInt8(6);
					output.writeUInt8(kind);
					output.writeInt32(parameter);
				case Abstract(name):
					output.writeUInt8(1);
					output.writeInt32(name);
				case Function(arguments, result):
					output.writeUInt8(2);
					writeInts(output, arguments);
					output.writeInt32(result);
				case Method(arguments, result):
					output.writeUInt8(9);
					writeInts(output, arguments);
					output.writeInt32(result);
				case Object(name, base, global, fields, methods, bindings, classId, interfaces):
					output.writeUInt8(3);
					output.writeInt32(name);
					output.writeInt32(classId);
					output.writeInt32(base);
					output.writeInt32(global);
					output.writeInt32(fields.length);
					for (field in fields) {
						output.writeInt32(field.name);
						output.writeInt32(field.type);
					}
					output.writeInt32(methods.length);
					for (method in methods) {
						output.writeInt32(method.name);
						output.writeInt32(method.functionIndex);
						output.writeInt32(method.prototype);
					}
					writeInts(output, bindings);
					writeInts(output, interfaces);
				case Structure(name, global, fields, methods, bindings, interfaces):
					output.writeUInt8(7);
					output.writeInt32(name);
					output.writeInt32(global);
					output.writeInt32(fields.length);
					for (field in fields) {
						output.writeInt32(field.name);
						output.writeInt32(field.type);
					}
					output.writeInt32(methods.length);
					for (method in methods) {
						output.writeInt32(method.name);
						output.writeInt32(method.functionIndex);
						output.writeInt32(method.prototype);
					}
					writeInts(output, bindings);
					writeInts(output, interfaces);
				case Virtual(name, fields):
					output.writeUInt8(4);
					output.writeInt32(name);
					output.writeInt32(fields.length);
					for (field in fields) {
						output.writeInt32(field.name);
						output.writeInt32(field.type);
					}
				case Enum(name, global, constructors):
					output.writeUInt8(5);
					output.writeInt32(name);
					output.writeInt32(global);
					output.writeInt32(constructors.length);
					for (constructor in constructors) {
						output.writeInt32(constructor.name);
						writeInts(output, constructor.params);
					}
			}
	}

	static function readList(input:BytesReader, stringCount:Int, globalCount:Int):Array<HlTypeDef> {
		var count = readCount(input), result:Array<HlTypeDef> = [];
		for (_ in 0...count)
			result.push(switch input.readUInt8() {
				case 0:
					var kind = input.readUInt8();
					if (kind > 23)
						throw new InternalError("Invalid HashLink simple type");
					Simple(cast kind);
				case 1: Abstract(input.readInt32());
				case 2: Function(readInts(input), input.readInt32());
				case 3:
					var name = input.readInt32(),
						classId = input.readInt32(),
						base = input.readInt32(),
						global = input.readInt32();
					var fields:Array<HlObjectField> = [];
					for (_ in 0...readCount(input))
						fields.push({name: input.readInt32(), type: input.readInt32()});
					var methods:Array<HlObjectMethod> = [];
					for (_ in 0...readCount(input))
						methods.push({
							name: input.readInt32(),
							functionIndex: input.readInt32(),
							prototype: input.readInt32()
						});
					var bindings = readInts(input);
					Object(name, base, global, fields, methods, bindings, classId, readInts(input));
				case 7:
					var name = input.readInt32(), global = input.readInt32();
					var fields:Array<HlObjectField> = [];
					for (_ in 0...readCount(input))
						fields.push({name: input.readInt32(), type: input.readInt32()});
					var methods:Array<HlObjectMethod> = [];
					for (_ in 0...readCount(input))
						methods.push({
							name: input.readInt32(),
							functionIndex: input.readInt32(),
							prototype: input.readInt32()
						});
					var bindings = readInts(input);
					Structure(name, global, fields, methods, bindings, readInts(input));
				case 4:
					var name = input.readInt32();
					var fields:Array<HlVirtualField> = [];
					for (_ in 0...readCount(input))
						fields.push({name: input.readInt32(), type: input.readInt32()});
					Virtual(name, fields);
				case 5:
					var name = input.readInt32(), global = input.readInt32();
					var constructors:Array<HlEnumConstructor> = [];
					for (_ in 0...readCount(input))
						constructors.push({name: input.readInt32(), params: readInts(input)});
					Enum(name, global, constructors);
				case 6: Parameterized(cast input.readUInt8(), input.readInt32());
				case 8: EnumTag(input.readInt32(), readInts(input));
				case 9: Method(readInts(input), input.readInt32());
				case 10:
					var kind:HlType = input.readUInt8();
					Flavored(kind, input.readUInt8());
				default: throw new InternalError("Unknown HashLink type state tag");
			});
		return result;
	}

	static function validateReferences(types:Array<HlTypeDef>, strings:Int, globals:Int):Void {
		for (definition in types)
			switch definition {
				case EnumTag(boxedType, cacheGlobals):
					validateTypeReference(boxedType, types.length);
					switch types[boxedType] {
						case Enum(_, _, constructors):
							if (constructors.length != cacheGlobals.length)
								throw new InternalError("Invalid HashLink enum tag case count");
							for (i in 0...constructors.length)
								if (constructors[i].params.length != 0)
									throw new InternalError("HashLink enum tag has payloads");
						default: throw new InternalError("Invalid HashLink enum tag boxed type");
					}
					for (global in cacheGlobals)
						if (global < 0 || global >= globals)
							throw new InternalError("Invalid HashLink enum tag cache global");
				case Simple(kind):
					if (kind == HlType.Ref || kind == HlType.Null || kind == HlType.Packed)
						throw new InternalError("Parameterized HashLink type stored without its parameter");
				case Flavored(kind, _):
					if (kind != HlType.Ui8 && kind != HlType.Ui16 && kind != HlType.I32)
						throw new InternalError("Invalid flavored HashLink type");
				case Parameterized(kind, parameter):
					if (kind != HlType.Ref && kind != HlType.Null && kind != HlType.Packed)
						throw new InternalError("Invalid parameterized HashLink type");
					validateTypeReference(parameter, types.length);
				case Abstract(name):
					validateStringReference(name, strings);
				case Function(arguments, result), Method(arguments, result):
					for (argument in arguments)
						validateTypeReference(argument, types.length);
					validateTypeReference(result, types.length);
				case Object(name, base, global, fields, methods, bindings, _, interfaces):
					validateStringReference(name, strings);
					if (base >= 0)
						validateTypeReference(base, types.length);
					for (type in interfaces)
						validateTypeReference(type, types.length);
					if (global < 0 || global > globals)
						throw new InternalError("Invalid HashLink object global");
					for (field in fields) {
						validateStringReference(field.name, strings);
						validateTypeReference(field.type, types.length);
					}
					for (method in methods) {
						validateStringReference(method.name, strings);
						if (method.functionIndex < 0 || (method.prototype < 0
							&& method.prototype != compiler.backend.hl.HlCode.TYPED_METHOD_PROTOTYPE))
							throw new InternalError("Invalid HashLink object method");
					}
					for (binding in bindings)
						if (binding < 0)
							throw new InternalError("Invalid HashLink object binding");
				case Structure(name, global, fields, methods, bindings, interfaces):
					validateStringReference(name, strings);
					for (type in interfaces)
						validateTypeReference(type, types.length);
					if (global < 0 || global > globals)
						throw new InternalError("Invalid HashLink structure global");
					for (field in fields) {
						validateStringReference(field.name, strings);
						validateTypeReference(field.type, types.length);
					}
					for (method in methods) {
						validateStringReference(method.name, strings);
						if (method.functionIndex < 0 || method.prototype < 0)
							throw new InternalError("Invalid HashLink structure method");
					}
					for (binding in bindings)
						if (binding < 0)
							throw new InternalError("Invalid HashLink structure binding");
				case Virtual(name, fields):
					validateStringReference(name, strings);
					for (field in fields) {
						validateStringReference(field.name, strings);
						validateTypeReference(field.type, types.length);
					}
				case Enum(name, global, constructors):
					validateStringReference(name, strings);
					if (global < 0)
						throw new InternalError("Invalid HashLink enum global");
					for (constructor in constructors) {
						validateStringReference(constructor.name, strings);
						for (parameter in constructor.params)
							validateTypeReference(parameter, types.length);
					}
			}
	}

	static function validateStringReference(index:Int, count:Int):Void {
		if (index < 0 || index >= count)
			throw new InternalError("Invalid HashLink type string reference");
	}

	static function validateTypeReference(index:Int, count:Int):Void {
		if (index < 0 || index >= count)
			throw new InternalError("Invalid HashLink type reference");
	}

	static function writeInts(output:BytesWriter, values:Array<Int>):Void {
		if (values.length > MAX_ITEMS)
			throw new InternalError("Too many HashLink type references");
		output.writeInt32(values.length);
		for (value in values)
			output.writeInt32(value);
	}

	static function readInts(input:BytesReader):Array<Int>
		return [for (_ in 0...readCount(input)) input.readInt32()];

	static function readCount(input:BytesReader):Int {
		var count = input.readInt32();
		if (count < 0 || count > MAX_ITEMS)
			throw new InternalError("Invalid HashLink type item count");
		return count;
	}
}
