package compiler.backend;

import compiler.core.DiskFiles;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import std.bytes.Bytes;
import std.bytes.BytesWriter;
import std.json.JsonValue;

typedef MemoryContract = {
	final name:String;
	final version:Int;
	final addressModel:String;
	final pageSize:Int;
	final hostBase:Int;
	final hostLimit:Int;
	final guestBase:Int;
	final guestLimit:Int;
	final memorySize:Int;
}

/** Loads and serializes the versioned host/guest linear-memory ABI. */
class MemoryContractCodec {
	public static inline final MAGIC = "HMC";
	public static inline final SECTION_NAME = "haxeon.memory.contract";
	public static inline final CURRENT_VERSION:Int = 1;
	public static inline final HOST_MANAGED_VERSION:Int = 2;

	public static inline function isHostManaged(contract:MemoryContract):Bool
		return contract.version == HOST_MANAGED_VERSION;

	public static function load(path:String):MemoryContract {
		var parsed:JsonValue;
		try {
			parsed = JsonValues.parse(DiskFiles.readText(path));
		} catch (error:Exception) {
			throw new InternalError('Invalid Wasm memory contract "$path": $error');
		}
		var result:MemoryContract = {
			name: requiredString(parsed, "name"),
			version: requiredInt(parsed, "version"),
			addressModel: requiredString(parsed, "address_model"),
			pageSize: requiredInt(parsed, "page_size"),
			hostBase: requiredInt(parsed, "host_base"),
			hostLimit: requiredInt(parsed, "host_limit"),
			guestBase: requiredInt(parsed, "guest_base"),
			guestLimit: requiredInt(parsed, "guest_limit"),
			memorySize: requiredInt(parsed, "memory_size")
		};
		validate(result);
		return result;
	}

	public static function validate(contract:MemoryContract):Void {
		if (contract.name != "nativekit-haxeon-linear-memory")
			throw new InternalError('Unsupported Wasm memory contract name "${contract.name}"');
		if (contract.addressModel != "wasm32")
			throw new InternalError('Unsupported Wasm memory address model "${contract.addressModel}"');
		if (contract.pageSize != 65536)
			throw new InternalError('Wasm memory contract page size must be 65536, got ${contract.pageSize}');
		if (contract.version == HOST_MANAGED_VERSION) {
			if (contract.hostBase != 0 || contract.hostLimit != 0 || contract.guestBase != 0
				|| contract.guestLimit != 0)
				throw new InternalError("Host-managed Wasm memory contract (version 2) must not define fixed partitions");
			if (contract.memorySize < 0 || contract.memorySize % contract.pageSize != 0)
				throw new InternalError("Host-managed Wasm memory contract size must be 0 or Wasm-page aligned");
			return;
		}
		if (contract.version != CURRENT_VERSION)
			throw new InternalError('Unsupported Wasm memory contract version ${contract.version}');
		if (contract.hostBase != 0 || contract.hostBase % 8 != 0 || contract.hostLimit % 8 != 0
			|| contract.guestBase % 8 != 0 || contract.guestLimit % 8 != 0)
			throw new InternalError("Wasm memory contract boundaries must be non-negative 8-byte aligned values");
		if (contract.hostBase >= contract.hostLimit
			|| contract.hostLimit != contract.guestBase
			|| contract.guestBase >= contract.guestLimit
			|| contract.guestLimit != contract.memorySize)
			throw new InternalError("Wasm memory contract partitions are not contiguous and ordered");
		if (contract.hostLimit % contract.pageSize != 0
			|| contract.guestBase % contract.pageSize != 0
			|| contract.guestLimit % contract.pageSize != 0)
			throw new InternalError("Wasm memory contract boundaries must be Wasm-page aligned");
	}

	/** Binary payload embedded in the guest Wasm custom section. */
	public static function encode(contract:MemoryContract):Bytes {
		validate(contract);
		var output = new BytesWriter();
		output.writeString(MAGIC);
		output.writeUInt8(contract.version);
		output.writeInt32(contract.pageSize);
		output.writeInt32(contract.hostBase);
		output.writeInt32(contract.hostLimit);
		output.writeInt32(contract.guestBase);
		output.writeInt32(contract.guestLimit);
		output.writeInt32(contract.memorySize);
		return output.toBytes();
	}

	static function requiredString(value:JsonValue, field:String):String {
		var result = JsonText.textOf(value.field(field));
		if (result == null || result == "")
			throw new InternalError('Wasm memory contract field "$field" must be a non-empty string');
		return result;
	}

	static function requiredInt(value:JsonValue, field:String):Int {
		var found = JsonText.field(value, field);
		if (found == null)
			throw new InternalError('Wasm memory contract field "$field" is required');
		var raw = found.asNumber();
		if (raw == null)
			throw new Exception(JsonValues.mismatch(found, "f64"));
		var result = Math.trunc(raw);
		if (result < 0 || raw != result)
			throw new InternalError('Wasm memory contract field "$field" must be a non-negative integer');
		return result;
	}
}
