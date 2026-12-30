package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;
import std.text.StringBuilder;

/** Deterministic, strictly validated persistence for IR types. */
class IrTypeCodec {
	static inline final VERSION = 9;
	static inline final MAX_DEPTH = 64;
	static inline final MAX_ARGUMENTS = 0x10000;
	static inline final MAX_STRING_BYTES = 0x100000;

	public static function encode(type:IrType):std.bytes.Bytes {
		var output = new BytesWriter();
		output.writeString("IRT");
		output.writeUInt8(VERSION);
		writeType(output, type, 0);
		return output.toBytes();
	}

	public static function decode(bytes:std.bytes.Bytes):IrType {
		var input = new BytesReader(bytes);
		try {
			if (input.readString(3) != "IRT")
				throw new InternalError("Invalid IR type state");
			var version = input.readUInt8();
			if (version < 1 || version > VERSION)
				throw new InternalError("Unsupported IR type state version");
			var result = readType(input, bytes.length, 0);
			if (input.position != bytes.length)
				throw new InternalError("Trailing IR type state data");
			return result;
		} catch (_:EndOfBytes) {
			throw new InternalError("Truncated IR type state");
		}
	}

	/**
	 * Writes `type`. With `erase`, names are written without their lambda ordinals (`IrBodyCodec.codeFingerprint`):
	 * a lambda's environment and the lambdas written in it are named after it, so without this a lambda that only moved among
	 * its siblings would look like different code.
	 */
	public static function writeType(output:BytesWriter, type:IrType, depth:Int, erase:Bool = false):Void {
		if (depth >= MAX_DEPTH)
			throw new InternalError("IR type nesting limit exceeded");
		switch type {
			case Void:
				output.writeUInt8(0);
			case I32:
				output.writeUInt8(1);
			case Bool:
				output.writeUInt8(2);
			case F64:
				output.writeUInt8(3);
			case Bytes:
				output.writeUInt8(4);
			case ManagedBytes:
				output.writeUInt8(14);
			case Dyn:
				output.writeUInt8(5);
			case SharedRef:
				output.writeUInt8(27);
			case TypeRef:
				output.writeUInt8(6);
			case Array(element):
				output.writeUInt8(7);
				writeType(output, element, depth + 1, erase);
			case Iterator(element):
				output.writeUInt8(15);
				writeType(output, element, depth + 1, erase);
			case Enum(symbol):
				writeNamed(output, 8, symbol, erase);
			case EnumTag(symbol):
				writeNamed(output, 19, symbol, erase);
			case Obj(symbol):
				writeNamed(output, 9, symbol, erase);
			case Abstract(symbol):
				writeNamed(output, 10, symbol, erase);
			case Virtual(symbol):
				writeNamed(output, 11, symbol, erase);
			case Structure(symbol):
				writeNamed(output, 26, symbol, erase);
			case Function(arguments, result):
				if (arguments.length > MAX_ARGUMENTS)
					throw new InternalError("Too many IR function type arguments");
				output.writeUInt8(12);
				output.writeInt32(arguments.length);
				for (argument in arguments)
					writeType(output, argument, depth + 1, erase);
				writeType(output, result, depth + 1, erase);
			case I64:
				output.writeUInt8(13);
			case RawPtr:
				output.writeUInt8(16);
			case F32:
				output.writeUInt8(17);
			case I8:
				output.writeUInt8(20);
			case U8:
				output.writeUInt8(21);
			case I16:
				output.writeUInt8(22);
			case U16:
				output.writeUInt8(23);
			case U32:
				output.writeUInt8(24);
			case U64:
				output.writeUInt8(25);
			case Nullable(element):
				output.writeUInt8(18);
				writeType(output, element, depth + 1, erase);
		}
	}

	public static function readType(input:BytesReader, totalLength:Int, depth:Int):IrType {
		if (depth >= MAX_DEPTH)
			throw new InternalError("IR type nesting limit exceeded");
		return switch input.readUInt8() {
			case 0: Void;
			case 1: I32;
			case 2: Bool;
			case 3: F64;
			case 4: Bytes;
			case 14: ManagedBytes;
			case 15: Iterator(readType(input, totalLength, depth + 1));
			case 5: Dyn;
			case 27: SharedRef;
			case 6: TypeRef;
			case 7: Array(readType(input, totalLength, depth + 1));
			case 8: Enum(SymbolTable.intern(readString(input, totalLength)));
			case 19: EnumTag(SymbolTable.intern(readString(input, totalLength)));
			case 9: Obj(SymbolTable.intern(readString(input, totalLength)));
			case 10: Abstract(SymbolTable.intern(readString(input, totalLength)));
			case 11: Virtual(SymbolTable.intern(readString(input, totalLength)));
			case 26: Structure(SymbolTable.intern(readString(input, totalLength)));
			case 12:
				var count = input.readInt32();
				if (count < 0 || count > MAX_ARGUMENTS)
					throw new InternalError("Invalid IR function type argument count");
				Function([for (_ in 0...count) readType(input, totalLength, depth + 1)],
					readType(input, totalLength, depth + 1));
			case 13: I64;
			case 16: RawPtr;
			case 17: F32;
			case 20: I8;
			case 21: U8;
			case 22: I16;
			case 23: U16;
			case 24: U32;
			case 25: U64;
			case 18: Nullable(readType(input, totalLength, depth + 1));
			default: throw new InternalError("Unknown IR type tag");
		};
	}

	static function writeNamed(output:BytesWriter, tag:Int, symbol:SymbolId, erase:Bool):Void {
		if (symbol.isNone())
			throw new InternalError("IR named type cannot be empty");
		var name = symbol.name();
		output.writeUInt8(tag);
		writeString(output, erase ? withoutOrdinals(name) : name);
	}

	/**
	 * `name` with every lambda ordinal (`#<digits>` ending a name or a step of one, see `LambdaName`) reduced to `#`.
	 * Haxe identifiers cannot contain `#`, so only the compiler's own separators are touched. It also takes text that names
	 * types, like a signature (`(Obj($lambda-env:...#0),I32)->I32`), where a name can end at `)`, `,` or `>`.
	 */
	public static function withoutOrdinals(name:String):String {
		if (!name.contains("#"))
			return name;
		var bytes = name.utf8Bytes(), result = new StringBuilder(), index = 0, kept = 0;
		while (index < bytes.length) {
			var code = bytes.get(index);
			index++;
			if (code != "#".code)
				continue;
			var end = index;
			while (end < bytes.length && bytes.get(end) >= "0".code && bytes.get(end) <= "9".code)
				end++;
			if (end > index && (end == bytes.length || endsStep(bytes.get(end)))) {
				result.append(name.slice(bytes.textIndex(kept), bytes.textIndex(index)));
				kept = index = end;
			}
		}
		result.append(name.slice(bytes.textIndex(kept)));
		return result.toString();
	}

	static function endsStep(code:Int):Bool
		return code == ":".code || code == ")".code || code == ",".code || code == ">".code;

	public static function writeString(output:BytesWriter, value:String):Void {
		var bytes = value.utf8Bytes();
		if (bytes.length > MAX_STRING_BYTES)
			throw new InternalError("IR state string is too long");
		output.writeInt32(bytes.length);
		for (i in 0...bytes.length)
			output.writeUInt8(bytes.get(i));
	}

	public static function readString(input:BytesReader, totalLength:Int):String {
		var length = input.readInt32();
		if (length < 0 || length > MAX_STRING_BYTES || length > totalLength - input.position)
			throw new InternalError("Invalid IR state string");
		var value = input.readString(length);
		if (value.isEmpty())
			throw new InternalError("IR state string cannot be empty");
		return value;
	}
}
