package compiler.abi;

import compiler.abi.RuntimeAbi.RuntimeAbiDescriptor;
import compiler.core.InternalError;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/** Strict deterministic persistence for the compiler's published runtime ABI. */
@:nullSafety(Strict)
class RuntimeAbiCodec {
	static inline final MAGIC = "ABI";
	static inline final VERSION = 3;
	static inline final MAX_ENTRIES = 0x100000;
	static inline final MAX_STRING_BYTES = 0x1000000;

	public static function encode(descriptor:RuntimeAbiDescriptor):Bytes {
		var output = new BytesOutput();
		output.bigEndian = false;
		output.writeString(MAGIC);
		output.writeByte(VERSION);
		writeMap(output, descriptor.functions);
		writeMap(output, descriptor.objects);
		writeMap(output, descriptor.interfaces);
		writeMap(output, descriptor.enums);
		writeMap(output, descriptor.globals);
		output.writeByte(descriptor.positional == null ? 0 : 1);
		if (descriptor.positional != null)
			writeMap(output, descriptor.positional);
		writeMap(output, descriptor.uninitialized);
		return output.getBytes();
	}

	public static function decode(bytes:Bytes):RuntimeAbiDescriptor {
		var input = new BytesInput(bytes);
		input.bigEndian = false;
		try {
			if (input.readString(3) != MAGIC)
				throw new InternalError("Invalid runtime ABI state");
			var version = input.readByte();
			if (version < 1 || version > VERSION)
				throw new InternalError("Unsupported runtime ABI state version");
			var functions = readMap(input, bytes.length),
				objects = readMap(input, bytes.length),
				interfaces = readMap(input, bytes.length),
				enums = readMap(input, bytes.length),
				globals = readMap(input, bytes.length), // Version 1 predates positional fingerprints; the planner then treats every group as renumbered.
				positional = version == 1 || input.readByte() == 0 ? null : readMap(input, bytes.length),
				// Before version 3 every module ran all its initializers.
				uninitialized:Map<String, String> = version < 3 ? [] : readMap(input, bytes.length);
			if (input.position != bytes.length)
				throw new InternalError("Trailing runtime ABI state data");
			return {
				functions: functions,
				objects: objects,
				interfaces: interfaces,
				enums: enums,
				globals: globals,
				uninitialized: uninitialized,
				positional: positional
			};
		} catch (_:haxe.io.Eof) {
			throw new InternalError("Truncated runtime ABI state");
		}
	}

	static function writeMap(output:BytesOutput, values:Map<String, String>):Void {
		var names = [for (name in values.keys()) name];
		names.sort(Reflect.compare);
		output.writeInt32(names.length);
		for (name in names) {
			var value = values.get(name);
			if (value == null)
				throw new InternalError('Missing runtime ABI value "$name"');
			writeString(output, name);
			writeString(output, value);
		}
	}

	static function readMap(input:BytesInput, totalLength:Int):Map<String, String> {
		var count = input.readInt32(), result:Map<String, String> = [];
		if (count < 0 || count > MAX_ENTRIES)
			throw new InternalError("Invalid runtime ABI entry count");
		for (_ in 0...count) {
			var name = readString(input, totalLength),
				value = readString(input, totalLength);
			if (result.exists(name))
				throw new InternalError("Duplicate runtime ABI name");
			result.set(name, value);
		}
		return result;
	}

	static function writeString(output:BytesOutput, value:String):Void {
		var bytes = Bytes.ofString(value);
		output.writeInt32(bytes.length);
		output.write(bytes);
	}

	static function readString(input:BytesInput, totalLength:Int):String {
		var length = input.readInt32();
		if (length < 0 || length > MAX_STRING_BYTES || length > totalLength - input.position)
			throw new InternalError("Invalid runtime ABI string");
		return input.readString(length);
	}
}
