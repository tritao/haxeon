package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrType;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/** Deterministic, strictly validated persistence for IR types. */
class IrTypeCodec {
	static inline final VERSION = 9;
	static inline final MAX_DEPTH = 64;
	static inline final MAX_ARGUMENTS = 0x10000;
	static inline final MAX_STRING_BYTES = 0x100000;

	public static function encode(type:IrType):haxe.io.Bytes {
		var output = new BytesOutput();
		output.bigEndian = false;
		output.writeString("IRT");
		output.writeByte(VERSION);
		writeType(output, type, 0);
		return output.getBytes();
	}

	public static function decode(bytes:haxe.io.Bytes):IrType {
		var input = new BytesInput(bytes);
		input.bigEndian = false;
		try {
			if (input.readString(3) != "IRT")
				throw new InternalError("Invalid IR type state");
			var version = input.readByte();
			if (version < 1 || version > VERSION)
				throw new InternalError("Unsupported IR type state version");
			var result = readType(input, bytes.length, 0);
			if (input.position != bytes.length)
				throw new InternalError("Trailing IR type state data");
			return result;
		} catch (_:haxe.io.Eof) {
			throw new InternalError("Truncated IR type state");
		}
	}

	/**
	 * Writes `type`. With `erase`, names are written without their lambda ordinals (`IrBodyCodec.codeFingerprint`):
	 * a lambda's environment and the lambdas written in it are named after it, so without this a lambda that only moved among
	 * its siblings would look like different code.
	 */
	public static function writeType(output:BytesOutput, type:IrType, depth:Int, erase:Bool = false):Void {
		if (depth >= MAX_DEPTH)
			throw new InternalError("IR type nesting limit exceeded");
		switch type {
			case Void:
				output.writeByte(0);
			case I32:
				output.writeByte(1);
			case Bool:
				output.writeByte(2);
			case F64:
				output.writeByte(3);
			case Bytes:
				output.writeByte(4);
			case ManagedBytes:
				output.writeByte(14);
			case Dyn:
				output.writeByte(5);
			case SharedRef:
				output.writeByte(27);
			case TypeRef:
				output.writeByte(6);
			case Array(element):
				output.writeByte(7);
				writeType(output, element, depth + 1, erase);
			case Iterator(element):
				output.writeByte(15);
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
				output.writeByte(12);
				output.writeInt32(arguments.length);
				for (argument in arguments)
					writeType(output, argument, depth + 1, erase);
				writeType(output, result, depth + 1, erase);
			case I64:
				output.writeByte(13);
			case RawPtr:
				output.writeByte(16);
			case F32:
				output.writeByte(17);
			case I8:
				output.writeByte(20);
			case U8:
				output.writeByte(21);
			case I16:
				output.writeByte(22);
			case U16:
				output.writeByte(23);
			case U32:
				output.writeByte(24);
			case U64:
				output.writeByte(25);
			case Nullable(element):
				output.writeByte(18);
				writeType(output, element, depth + 1, erase);
		}
	}

	public static function readType(input:BytesInput, totalLength:Int, depth:Int):IrType {
		if (depth >= MAX_DEPTH)
			throw new InternalError("IR type nesting limit exceeded");
		return switch input.readByte() {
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

	static function writeNamed(output:BytesOutput, tag:Int, symbol:SymbolId, erase:Bool):Void {
		if (symbol.isNone())
			throw new InternalError("IR named type cannot be empty");
		var name = symbol.name();
		output.writeByte(tag);
		writeString(output, erase ? withoutOrdinals(name) : name);
	}

	/**
	 * `name` with every lambda ordinal (`#<digits>` ending a name or a step of one, see `LambdaName`) reduced to `#`.
	 * Haxe identifiers cannot contain `#`, so only the compiler's own separators are touched. It also takes text that names
	 * types, like a signature (`(Obj($lambda-env:...#0),I32)->I32`), where a name can end at `)`, `,` or `>`.
	 */
	public static function withoutOrdinals(name:String):String {
		if (name.indexOf("#") < 0)
			return name;
		var result = new StringBuf(), index = 0;
		while (index < name.length) {
			var code = StringTools.fastCodeAt(name, index);
			result.addChar(code);
			index++;
			if (code != "#".code)
				continue;
			var end = index;
			while (end < name.length && StringTools.fastCodeAt(name, end) >= "0".code
				&& StringTools.fastCodeAt(name, end) <= "9".code)
				end++;
			if (end > index && (end == name.length || endsStep(StringTools.fastCodeAt(name, end))))
				index = end;
		}
		return result.toString();
	}

	static function endsStep(code:Int):Bool
		return code == ":".code || code == ")".code || code == ",".code || code == ">".code;

	public static function writeString(output:BytesOutput, value:String):Void {
		var len = value.length;
		var ascii = true;
		for (i in 0...len)
			if (StringTools.fastCodeAt(value, i) >= 0x80) {
				ascii = false;
				break;
			}
		if (ascii) {
			if (len > MAX_STRING_BYTES)
				throw new InternalError("IR state string is too long");
			output.writeInt32(len);
			for (i in 0...len)
				output.writeByte(StringTools.fastCodeAt(value, i));
			return;
		}
		var bytes = haxe.io.Bytes.ofString(value);
		if (bytes.length > MAX_STRING_BYTES)
			throw new InternalError("IR state string is too long");
		output.writeInt32(bytes.length);
		output.write(bytes);
	}

	public static function readString(input:BytesInput, totalLength:Int):String {
		var length = input.readInt32();
		if (length < 0 || length > MAX_STRING_BYTES || length > totalLength - input.position)
			throw new InternalError("Invalid IR state string");
		var value = input.readString(length);
		if (value.length == 0)
			throw new InternalError("IR state string cannot be empty");
		return value;
	}
}
