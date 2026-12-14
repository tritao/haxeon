package compiler.semantic;

import compiler.core.InternalError;
import compiler.semantic.SemanticSignature;
import compiler.types.Type.CompilerType;
import haxe.io.Bytes;
import haxe.io.BytesInput;
import haxe.io.BytesOutput;

/** Structured identity and deterministic naming for generated generic ABI bodies. */
typedef GenericSpecialization = {
	final origin:String;
	final representations:Array<CompilerType>;
	final name:String;
	final isNew:Bool;
}

@:nullSafety(Strict)
class GenericSpecializationRegistry {
	var names:Map<String, String> = [];

	public function new(?state:Bytes) {
		if (state != null)
			restore(state);
	}

	public function copy():GenericSpecializationRegistry {
		var result = new GenericSpecializationRegistry();
		result.names = names.copy();
		return result;
	}

	/** Merges all entries from `other` into this registry (entries are deterministic by key). */
	public function mergeFrom(other:GenericSpecializationRegistry):Void
		for (key => name in other.names)
			if (!names.exists(key))
				names.set(key, name);

	public function exportState():Bytes {
		var keys = [for (key in names.keys()) key];
		keys.sort(Reflect.compare);
		var output = new BytesOutput();
		output.bigEndian = false;
		output.writeString("GSR");
		output.writeByte(1);
		output.writeInt32(keys.length);
		for (key in keys) {
			var name = names.get(key);
			if (name == null)
				throw new InternalError("Missing generic specialization");
			writeString(output, key);
			writeString(output, name);
		}
		return output.getBytes();
	}

	function restore(state:Bytes):Void {
		var input = new BytesInput(state);
		var restoredNames:Map<String, Bool> = [];
		input.bigEndian = false;
		try {
			if (input.readString(3) != "GSR" || input.readByte() != 1)
				throw new InternalError("Invalid generic specialization state");
			var count = input.readInt32();
			if (count < 0 || count > 0x100000)
				throw new InternalError("Invalid generic specialization count");
			for (_ in 0...count) {
				var key = readString(input), name = readString(input);
				if (names.exists(key))
					throw new InternalError("Duplicate generic specialization");
				if (restoredNames.exists(name))
					throw new InternalError("Generic specialization name collision");
				names.set(key, name);
				restoredNames.set(name, true);
			}
			if (input.position != state.length)
				throw new InternalError("Trailing generic specialization state");
		} catch (_:haxe.io.Eof) {
			throw new InternalError("Truncated generic specialization state");
		}
	}

	static function writeString(output:BytesOutput, value:String):Void {
		var bytes = Bytes.ofString(value);
		output.writeInt32(bytes.length);
		output.write(bytes);
	}

	static function readString(input:BytesInput):String {
		var length = input.readInt32();
		if (length < 0 || length > 0x100000)
			throw new InternalError("Invalid generic specialization string");
		return input.readString(length);
	}

	public function request(origin:String, representations:Array<CompilerType>,
			?policies:Array<String>):GenericSpecialization {
		var signature = [for (type in representations) SemanticSignature.type(type)].join(","),
			policy = policies == null ? "legacy" : policies.join(","),
			key = GeneratedNames.specializationKey(origin, policy, signature);
		var existing = names.get(key);
		if (existing != null) {
			var resolvedName:String = existing;
			return {
				origin: origin,
				representations: representations.copy(),
				name: resolvedName,
				isNew: false
			};
		}
		var name = GeneratedNames.specialization(key);
		names.set(key, name);
		return {
			origin: origin,
			representations: representations.copy(),
			name: name,
			isNew: true
		};
	}
}
