package compiler.types;

import compiler.core.InternalError;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;

/** Persistent runtime-independent identity of a declared source type. */
abstract StableTypeId(Int) from Int to Int {}

/** Persistent identity of a field within its declaring type. */
abstract StableFieldId(Int) from Int to Int {}

/** Persistent identity of a method within its declaring type. */
abstract StableMethodId(Int) from Int to Int {}

/** Name and canonical semantic type supplied when declaring a field layout. */
typedef DeclaredField = {
	final name:String;
	final type:String;
}

/** Name and canonical signature supplied when declaring a method. */
typedef DeclaredMethod = {
	final name:String;
	final signature:String;
}

/** Stable field identity and its current physical layout slot. */
class TypeField {
	public final id:StableFieldId;
	public final name:String;
	public final type:String;
	public final slot:Int;

	public function new(id, name, type, slot) {
		this.id = id;
		this.name = name;
		this.type = type;
		this.slot = slot;
	}
}

/** Stable method identity and its current semantic signature. */
class TypeMethod {
	public final id:StableMethodId;
	public final name:String;
	public final signature:String;

	public function new(id, name, signature) {
		this.id = id;
		this.name = name;
		this.signature = signature;
	}
}

/** Current source-level layout and identities of a declared class. */
final class TypeDescriptor {
	public final id:StableTypeId;
	public final name:String;
	public final isValue:Bool;
	public final base:Null<String>;
	public final fields:Array<TypeField>;
	public final methods:Array<TypeMethod>;

	public function new(id, name, base, fields, methods, isValue = false) {
		this.id = id;
		this.name = name;
		this.isValue = isValue;
		this.base = base;
		this.fields = fields;
		this.methods = methods;
	}
}

/** Compatibility of a class declaration with its previously registered layout. */
enum TypeCompatibility {
	NewType;
	Compatible;
	/** The same methods, in the same order, some with another signature. */
	MethodSignatureChanged;
	/** A method added, removed, renamed or moved. */
	MethodsChanged;
	LayoutChanged;
	BaseChanged;
}

/** Registered descriptor paired with its compatibility classification. */
typedef TypeDeclarationResult = {
	final descriptor:TypeDescriptor;
	final compatibility:TypeCompatibility;
}

/** Stable source-level identities, independent of transient HashLink indices. */
class TypeRegistry {
	static inline final MAGIC = "TID";
	static inline final VERSION = 1;

	var ids:Map<String, Int> = [];
	var descriptors:Map<String, TypeDescriptor> = [];
	var nextId:Int = 1;

	// A signature edit changes descriptors alone. Assigning a stable id need not copy any layouts.
	var sharedIds = false;
	var sharedDescriptors = false;

	public function new(?state:Bytes) {
		if (state != null)
			importState(state);
	}

	/** A registry the copy's changes do not reach; the two share their tables until either changes. */
	public function copy():TypeRegistry {
		var result = new TypeRegistry();
		result.ids = ids;
		result.descriptors = descriptors;
		result.nextId = nextId;
		sharedIds = result.sharedIds = true;
		sharedDescriptors = result.sharedDescriptors = true;
		return result;
	}

	public function clear():Void {
		ids = [];
		descriptors = [];
		sharedIds = sharedDescriptors = false;
	}

	function ownIds():Void
		if (sharedIds) {
			ids = ids.copy();
			sharedIds = false;
		}

	function ownDescriptors():Void
		if (sharedDescriptors) {
			descriptors = descriptors.copy();
			sharedDescriptors = false;
		}

	public function declareClass(name:String, base:Null<String>, fields:Array<DeclaredField>,
			methods:Array<DeclaredMethod>,
			isValue = false):TypeDeclarationResult {
		var previous = descriptors.get(name),
			compatibility = classify(previous, base, fields, methods, isValue);
		// Identities follow from the names and slots from the order. Reuse before constructing any keys.
		if (previous != null && compatibility == Compatible)
			return {descriptor: previous, compatibility: compatibility};
		var typeId:StableTypeId = idFor("type:" + name);
		var typeFields = [];
		for (slot in 0...fields.length) {
			var field = fields[slot];
			typeFields.push(new TypeField(idFor("field:" + name + ":" + field.name), field.name, field.type, slot));
		}
		var typeMethods = [];
		for (method in methods)
			typeMethods.push(new TypeMethod(idFor("method:" + name + ":" + method.name), method.name,
				method.signature));
		var descriptor = new TypeDescriptor(typeId, name, base, typeFields, typeMethods, isValue);
		ownDescriptors();
		descriptors.set(name, descriptor);
		return {descriptor: descriptor, compatibility: compatibility};
	}

	/**
	 * Forgets the class `name`, which left the program, and the identities of it and its members: declared again, it is new. Only for
	 * a session that publishes nothing (`Publication`): a running program holds objects by these identities.
	 */
	public function forget(name:String):Void {
		var known = descriptors.get(name);
		if (known == null)
			return;
		ownDescriptors();
		ownIds();
		descriptors.remove(name);
		ids.remove("type:" + name);
		for (field in known.fields)
			ids.remove("field:" + name + ":" + field.name);
		for (method in known.methods)
			ids.remove("method:" + name + ":" + method.name);
	}

	public function get(name:String):Null<TypeDescriptor>
		return descriptors.get(name);

	public function stableId(kind:String, qualifiedName:String):Int
		return idFor(kind + ":" + qualifiedName);

	public function exportState():Bytes {
		var names = [for (name in ids.keys()) name];
		std.Comparison.sort(names);
		var output = new BytesWriter();
		output.writeString(MAGIC);
		output.writeUInt8(VERSION);
		output.writeInt32(names.length);
		for (name in names) {
			var id = ids.get(name) ?? throw new InternalError('Missing stable type ID for "$name"'),
				value = Bytes.ofString(name);
			output.writeInt32(id);
			output.writeInt32(value.length);
			output.writeBytes(value);
		}
		return output.toBytes();
	}

	function importState(state:Bytes):Void {
		var input = new BytesReader(state);
		try {
			if (input.readString(3) != MAGIC || input.readUInt8() != VERSION)
				throw new InternalError("Invalid type identity state");
			var count = input.readInt32();
			if (count < 0 || count > 0x100000)
				throw new InternalError("Invalid type identity count");
			for (_ in 0...count) {
				var id = input.readInt32(), length = input.readInt32();
				if (id <= 0 || length < 0 || length > 0x100000)
					throw new InternalError("Invalid type identity entry");
				var name = input.readString(length);
				if (ids.exists(name))
					throw new InternalError("Duplicate type identity name");
				ids.set(name, id);
				if (id >= nextId)
					nextId = id + 1;
			}
			if (input.position != state.length)
				throw new InternalError("Trailing type identity data");
		} catch (_:EndOfBytes) {
			throw new InternalError("Truncated type identity state");
		}
	}

	function idFor(name:String):Int {
		var existing = ids.get(name);
		if (existing != null)
			return existing;
		var result = nextId++;
		ownIds();
		ids.set(name, result);
		return result;
	}

	static function classify(previous:Null<TypeDescriptor>, base:Null<String>, fields:Array<DeclaredField>,
			methods:Array<DeclaredMethod>, isValue:Bool):TypeCompatibility {
		if (previous == null)
			return NewType;
		if (previous.base != base)
			return BaseChanged;
		if (previous.isValue != isValue)
			return LayoutChanged;
		if (previous.fields.length != fields.length)
			return LayoutChanged;
		for (i in 0...fields.length) {
			var oldField = previous.fields[i], newField = fields[i];
			if (oldField.name != newField.name || oldField.type != newField.type)
				return LayoutChanged;
		}
		if (previous.methods.length != methods.length)
			return MethodsChanged;
		var signatureChanged = false;
		for (i in 0...methods.length) {
			var oldMethod = previous.methods[i],
				newMethod = methods[i];
			if (oldMethod.name != newMethod.name)
				return MethodsChanged;
			if (oldMethod.signature != newMethod.signature)
				signatureChanged = true;
		}
		return signatureChanged ? MethodSignatureChanged : Compatible;
	}
}
