package compiler.backend.hl.persistence;

import compiler.abi.RuntimeAbi.RuntimeAbiDescriptor;
import compiler.abi.RuntimeAbiCodec;
import compiler.core.InternalError;
import compiler.ir.Ir.IrClassIdState;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;
import std.time.Clock;

/** Compiler identity and acknowledged publication baseline restored across sessions. */
typedef HlPersistentIdentity = {
	final moduleId:Bytes;
	final typeState:Null<Bytes>;
	final publishedAbi:Null<RuntimeAbiDescriptor>;
	final publicationTracking:Bool;
	final acknowledgedRevision:Int;
	final acknowledgedAbi:Null<RuntimeAbiDescriptor>;
	final assemblerState:Null<Bytes>;
	final specializationState:Null<Bytes>;
	final classIds:Null<IrClassIdState>;
}

/** Encodes runtime manifests and persistent compiler identity state. */
class HlRuntimeIdentity {
	/** Version 16: struct types list the interfaces they implement, as object types do.
	 * Version 15: patches are HLP 14, whose sections place their code by anchors; a runtime of an earlier one cannot read it.
	 * Version 14: patches are HLP 13, which has the hashes of its sections' files.
	 * Version 13: object types list the interfaces they implement, in place of a cache field each.
	 * Version 12: the session's class ids, which the running module's types carry.
	 * Version 11: the loader gives functions their stable ids, so the state keeps none.
	 * Version 10: live modules are module sections, whose slots and stable ids the loader gives.
	 * Version 9: virtual types retain their nominal interface identities.
	 * Version 8: objects carry an unnamed field per implemented interface to cache its virtual, so earlier type tables cannot be patched.
	 * Version 7: Strings are HashLink String objects.
	 */
	public static inline final VERSION = 16;

	/**
	 * HLI 4: the module id, the revision and the name of the module's initializer. The loader gives every function its stable id
	 * (`hl_runtime_module_function_id` finds one by name), so the identity lists none.
	 */
	public static inline final RUNTIME_VERSION = 4;

	/** The function a module runs when it loads, when it has one. */
	public static inline final INITIALIZER = "__init";

	@:processWide("makes each identity this process mints distinct; a process-wide counter by design")
	static var sequence = 1;

	public static function createModuleId():Bytes {
		var out = Bytes.alloc(16), now = std.Int64.fromFloat(Clock.unixTime() * 1000), id = sequence++;
		out.setInt32(0, now.low);
		out.setInt32(4, now.high);
		out.setInt32(8, SystemRandom.next(0x3FFFFFFF));
		out.setInt32(12, id);
		return out;
	}

	/** The HLI of revision `revision` of module `moduleId`; `initialized` says whether the module has an initializer to run. */
	public static function encode(moduleId:Bytes, revision:Int, initialized:Bool):Bytes {
		if (moduleId.length != 16)
			throw new InternalError("Module ID must contain 16 bytes");
		if (revision < 0)
			throw new InternalError("Runtime revision cannot be negative");
		var initializer = Bytes.ofString(initialized ? INITIALIZER : "");
		var out = new BytesWriter();
		out.writeString("HLI");
		out.writeUInt8(RUNTIME_VERSION);
		out.writeBytes(moduleId);
		out.writeInt32(revision);
		out.writeInt32(initializer.length);
		out.writeBytes(initializer);
		return out.toBytes();
	}

	public static function encodePersistent(moduleId:Bytes, ?typeState:Bytes,
			?publishedAbi:RuntimeAbiDescriptor,
			publicationTracking:Bool = false, acknowledgedRevision:Int = 0, ?acknowledgedAbi:RuntimeAbiDescriptor,
			?assemblerState:Bytes,
			?specializationState:Bytes, ?classIds:IrClassIdState):Bytes {
		if (moduleId.length != 16)
			throw new InternalError("Module ID must contain 16 bytes");
		var tracking = publicationTracking == true, ackRevision = acknowledgedRevision ?? 0;
		if (ackRevision < 0
			|| (!tracking && (ackRevision != 0 || acknowledgedAbi != null))
			|| (ackRevision > 0 && (acknowledgedAbi == null || assemblerState == null))
			|| (ackRevision == 0 && assemblerState != null))
			throw new InternalError("Invalid acknowledged publication state");
		var out = new BytesWriter();
		out.writeString("HCS");
		out.writeUInt8(VERSION);
		out.writeBytes(moduleId);
		var types = typeState == null ? Bytes.alloc(0) : typeState;
		out.writeInt32(types.length);
		out.writeBytes(types);
		var abi = publishedAbi == null ? Bytes.alloc(0) : RuntimeAbiCodec.encode(publishedAbi);
		out.writeInt32(abi.length);
		out.writeBytes(abi);
		out.writeUInt8(tracking ? 1 : 0);
		out.writeInt32(ackRevision);
		var acknowledged = acknowledgedAbi == null ? Bytes.alloc(0) : RuntimeAbiCodec.encode(acknowledgedAbi);
		out.writeInt32(acknowledged.length);
		out.writeBytes(acknowledged);
		var backend = assemblerState == null ? Bytes.alloc(0) : assemblerState;
		out.writeInt32(backend.length);
		out.writeBytes(backend);
		var specializations = specializationState == null ? Bytes.alloc(0) : specializationState;
		out.writeInt32(specializations.length);
		out.writeBytes(specializations);
		// The class ids by name, in name order so equal states encode alike, then the next free id; -1 for none.
		if (classIds == null)
			out.writeInt32(-1);
		else {
			var entries = [for (name => id in classIds.ids) {name: name, id: id}];
			entries.sort((left, right) -> left.name < right.name ? -1 : left.name > right.name ? 1 : 0);
			out.writeInt32(entries.length);
			for (entry in entries) {
				var text = Bytes.ofString(entry.name);
				out.writeInt32(text.length);
				out.writeBytes(text);
				out.writeInt32(entry.id);
			}
			out.writeInt32(classIds.next);
		}
		return out.toBytes();
	}

	public static function decodePersistent(bytes:Bytes):HlPersistentIdentity {
		var input = new BytesReader(bytes);
		try {
			if (input.readString(3) != "HCS")
				throw new InternalError("Invalid compiler identity state");
			var version = input.readUInt8();
			if (version != VERSION)
				throw new InternalError("Invalid compiler identity state");
			var moduleId = input.readBytes(16);
			var typeLength = input.readInt32();
			if (typeLength < 0 || typeLength > 0x10000000 || typeLength > bytes.length - input.position)
				throw new InternalError("Invalid compiler type identity state");
			var typeState:Null<Bytes> = input.readBytes(typeLength);
			var publishedAbi:Null<RuntimeAbiDescriptor> = null;
			var abiLength = input.readInt32();
			if (abiLength < 0 || abiLength > 0x10000000 || abiLength > bytes.length - input.position)
				throw new InternalError("Invalid published ABI state");
			if (abiLength > 0)
				publishedAbi = RuntimeAbiCodec.decode(input.readBytes(abiLength));
			var trackingByte = input.readUInt8();
			if (trackingByte != 0 && trackingByte != 1)
				throw new InternalError("Invalid publication tracking state");
			var publicationTracking = trackingByte == 1,
				acknowledgedRevision = input.readInt32(),
				acknowledgedLength = input.readInt32();
			if (acknowledgedRevision < 0
				|| acknowledgedLength < 0
				|| acknowledgedLength > 0x10000000
				|| acknowledgedLength > bytes.length - input.position)
				throw new InternalError("Invalid acknowledged publication state");
			var acknowledgedAbi:Null<RuntimeAbiDescriptor> = acknowledgedLength == 0
				? null : RuntimeAbiCodec.decode(input.readBytes(acknowledgedLength));
			if ((!publicationTracking && (acknowledgedRevision != 0 || acknowledgedAbi != null))
				|| (acknowledgedRevision > 0 && acknowledgedAbi == null))
				throw new InternalError("Invalid acknowledged publication state");
			var assemblerLength = input.readInt32();
			if (assemblerLength < 0 || assemblerLength > 0x10000000 || assemblerLength > bytes.length - input.position)
				throw new InternalError("Invalid assembler baseline state");
			var assemblerState:Null<Bytes> = assemblerLength == 0 ? null : input.readBytes(assemblerLength);
			if ((acknowledgedRevision > 0 && assemblerState == null)
				|| (acknowledgedRevision == 0 && assemblerState != null))
				throw new InternalError("Invalid acknowledged assembler baseline");
			var specializationLength = input.readInt32();
			if (specializationLength < 0 || specializationLength > 0x10000000
				|| specializationLength > bytes.length - input.position)
				throw new InternalError("Invalid generic specialization state");
			var specializationState:Null<Bytes> = specializationLength == 0
				? null : input.readBytes(specializationLength);
			var classIds:Null<IrClassIdState> = null, classCount = input.readInt32();
			if (classCount < -1 || classCount > bytes.length - input.position)
				throw new InternalError("Invalid class id state");
			if (classCount >= 0) {
				var ids:Map<String, Int> = [];
				for (_ in 0...classCount) {
					var length = input.readInt32();
					if (length < 0 || length > bytes.length - input.position)
						throw new InternalError("Invalid class id state");
					var name = input.readString(length), id = input.readInt32();
					if (id < 0 || ids.exists(name))
						throw new InternalError("Invalid class id state");
					ids.set(name, id);
				}
				var next = input.readInt32();
				for (id in ids)
					if (id >= next)
						throw new InternalError("Invalid class id state");
				classIds = {ids: ids, next: next, ofProgram: false, parents: null, subtrees: null};
			}
			if (input.position != bytes.length)
				throw new InternalError("Trailing compiler identity data");
			return {
				moduleId: moduleId,
				typeState: typeState,
				publishedAbi: publishedAbi,
				publicationTracking: publicationTracking,
				acknowledgedRevision: acknowledgedRevision,
				acknowledgedAbi: acknowledgedAbi,
				assemblerState: assemblerState,
				specializationState: specializationState,
				classIds: classIds
			};
		} catch (_:EndOfBytes) {
			throw new InternalError("Truncated compiler identity state");
		}
	}
}
