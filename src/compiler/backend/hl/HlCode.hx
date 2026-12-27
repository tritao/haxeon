package compiler.backend.hl;

import compiler.backend.hl.HlType.HlValueKind;
import compiler.core.InternalError;
import portable.Lz4;

/** In-memory representation of one complete HashLink bytecode module. */
class HlCode {
	/**
	 * HLB 11: HLB 8 with each object and struct type's class id after its name (10) and the interfaces it implements after its
	 * binding count, their types after its bindings (11). 9 is the module of sections (`HlStaticLink`).
	 */
	public static inline final VERSION = 11;

	/** Private value-ABI metadata, excluded from source methods and reflection. */
	public static inline final TYPED_METHOD_PROTOTYPE = -2;

	public var ints:Array<Int> = [];
	public var floats:Array<Float> = [];
	public var strings:Array<String> = [];
	public var types:Array<HlTypeDef> = [];
	public var globals:Array<Int> = [];
	public var natives:Array<HlNative> = [];
	/**
	 * The functions, with the indices of these tables, or, in a sectioned build (`relocations`), each with the indices of the
	 * build that lowered it.
	 */
	public var functions:Array<HlFunction> = [];

	/**
	 * In a sectioned build, where these tables hold what each of `functions` names: such a module is written as sections only
	 * (`HlSectionWriter`), and a reader of its functions' indices goes through this.
	 */
	public var relocations:Null<compiler.backend.hl.incremental.HlRelocations> = null;

	/** Objects the VM creates when the module loads, each stored in one global. */
	public var constants:Array<HlConstant> = [];

	/** The name of each function, by its position in `functions`: what a module of sections keys it by (`HlSectionWriter`). */
	public var functionNames:Array<String> = [];

	/**
	 * The key of each object a live rename gave another name than its definition keeps, by type index (`HlSymbolTable.renamedTypeKeys`);
	 * every other type is keyed by its definition's name.
	 */
	public var typeKeys:Map<Int, String> = [];

	/** The name of each global, by index, or null for one the symbol tables name by what it belongs to (a class value). */
	public var globalNames:Array<Null<String>> = [];

	public var debugSections:Array<HlDebugSection> = [];

	/** The lifetime group of each type that names one (docs/adr/0037), written as an optional section (`HlWriter.LIFETIME_GROUPS`). */
	public var typeLifetimes:Array<HlTypeLifetimes> = [];
	public var sourceSnapshots:Array<HlSourceSnapshot> = [];

	/**
	 * The build's texts the module's lines are in, by hash: its snapshots, when it carries them. The module's sections place the
	 * declarations of each (`HlSectionWriter`).
	 */
	public var sourceTexts:Array<HlSourceSnapshot> = [];
	public var entryPoint:Int = 0;

	/** The sources the functions' debug locations count from (`HlDebugLocation`): the build's, or none for a module made without. */
	public var sources:compiler.core.SourceAnchor.SourceAnchors = new compiler.core.SourceAnchor.SourceAnchors([]);

	public function new() {}

	/** Sets `typeLifetimes` from `groupOf`, the group of a type by its name: of the objects, structs and enums named one. */
	public function assignLifetimes(groupOf:(String) -> Null<String>):Void {
		var byGroup:Map<String, Array<Int>> = [], order:Array<String> = [];
		for (index in 0...types.length) {
			var group = switch types[index] {
				case Object(name, _, _, _, _, _, _, _) | Structure(name, _, _, _, _, _) | Enum(name, _,
					_): groupOf(strings[name]);
				default: null;
			}
			if (group == null)
				continue;
			var members = byGroup.get(group);
			if (members == null) {
				members = [];
				byGroup.set(group, members);
				order.push(group);
			}
			members.push(index);
		}
		order.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		typeLifetimes = [for (group in order) {group: group, types: byGroup.get(group) ?? []}];
	}
}

/** One lifetime group: its name, and the indices of its types, ascending. */
typedef HlTypeLifetimes = {
	final group:String;
	final types:Array<Int>;
}

/** A constant object: `fields` are table indices, in the object's field order (an int index, a string index, a type index or a global). */
typedef HlConstant = {
	final global:Int;
	final fields:Array<Int>;
}

/** Independently versioned, length-delimited HLB debug metadata. */
/**
 * One HLB debug section. A section derived from what the module already holds (the opcode source spans, the source snapshots) is not
 * stored: `lazy` keeps only how to produce it, and `payload` encodes it on each access, so a module that is kept between builds does not
 * also keep tens of megabytes of encoded sections that the writer would encode again.
 */
class HlDebugSection {
	public final kind:Int;
	public final version:Int;

	/** The header flags, less HlWriter.COMPRESSED, which the writer sets when it compresses the payload. */
	public final flags:Int;

	/** The LZ4 level the writer compresses the payload at (Lz4.FAST or HC's 1 to 12), or null to store it as it is. */
	public final compression:Null<Int>;

	public var payload(get, never):portable.io.SegmentedBytes;

	final stored:Null<portable.io.SegmentedBytes>;
	final produce:Null<() -> portable.io.SegmentedBytes>;

	function new(kind:Int, version:Int, flags:Int, compression:Null<Int>, stored:Null<portable.io.SegmentedBytes>,
			produce:Null<() -> portable.io.SegmentedBytes>) {
		this.kind = kind;
		this.version = version;
		this.flags = flags;
		this.compression = compression;
		this.stored = stored;
		this.produce = produce;
	}

	public static function of(kind:Int, version:Int, flags:Int, payload:haxe.io.Bytes, ?compression:Int):HlDebugSection
		return new HlDebugSection(kind, version, flags, compression, portable.io.SegmentedBytes.ofBytes(payload), null);

	public static function lazy(kind:Int, version:Int, flags:Int, @:escaping produce:() -> portable.io.SegmentedBytes,
			?compression:Int):HlDebugSection
		return new HlDebugSection(kind, version, flags, compression, null, produce);

	/** Whether the section has a payload at all, without producing a derived one. */
	public function hasPayload():Bool
		return stored != null || produce != null;

	function get_payload():portable.io.SegmentedBytes {
		if (stored != null)
			return stored;
		var encode = produce;
		if (encode == null)
			throw new InternalError("Debug section has no payload");
		return encode();
	}
}

/** UTF-8 source contents addressed by the hash carried in debug locations. */
typedef HlSourceSnapshot = {
	final sourceHash:Int;

	/** The files of the build that hold this text, in order. */
	final paths:Array<String>;
	final content:haxe.io.Bytes;
}

/** Stable debugger identity for a compiled function. */
typedef HlFunctionIdentity = {
	final stableId:Int;
	final functionIndex:Int;
	final qualifiedName:String;
	final displayName:String;
	final sourcePath:String;
	final start:Int;
	final end:Int;
	final line:Int;
	final flags:Int;
}

/** HashLink type-table entry whose references are indices into {@link HlCode.types}. */
enum HlTypeDef {
	Simple(kind:HlType);

	/** A scalar storage kind whose bits hold a value of another sign (`HlValueKind`), as a sized integer's field stores it. */
	Flavored(kind:HlType, value:HlValueKind);
	/** Four-byte nominal enum tag; cache globals are ordinary GC roots. */
	EnumTag(boxedType:Int, cacheGlobals:Array<Int>);
	Parameterized(kind:HlType, parameter:Int);
	Abstract(name:Int);
	Function(arguments:Array<Int>, result:Int);

	/** HashLink's method type (HMETHOD): a function type other compilers give methods. Haxeon writes Function; it reads both. */
	Method(arguments:Array<Int>, result:Int);
	/**
	 * `classId`: the class's dense id (`IrProgram.classIds`), the key of the interface dispatch tables, or -1 for none. `interfaces`:
	 * the virtual types of the interfaces the class itself declares, closed over interface bases (a base's are its own), which a
	 * reflective type test reads (`hx_implements`).
	 */
	Object(name:Int, base:Int, global:Int, fields:Array<HlObjectField>, methods:Array<HlObjectMethod>,
		bindings:Array<Int>, classId:Int, interfaces:Array<Int>);

	/** A struct, which a Dynamic holds in a box of this type. `interfaces`: those it implements, as an `Object`'s. */
	Structure(name:Int, global:Int, fields:Array<HlObjectField>, methods:Array<HlObjectMethod>, bindings:Array<Int>,
		interfaces:Array<Int>);

	Virtual(name:Int, fields:Array<HlVirtualField>);
	Enum(name:Int, global:Int, constructors:Array<HlEnumConstructor>);
}

/** Serialized object field expressed with string- and type-table indices. */
typedef HlObjectField = {
	final name:Int;
	final type:Int;
}

/** Serialized object method binding expressed with global function indices. */
typedef HlObjectMethod = {
	final name:Int;
	final functionIndex:Int;
	final prototype:Int;
}

/** Serialized field contract in a HashLink virtual type. */
typedef HlVirtualField = {
	final name:Int;
	final type:Int;
}

/** Serialized enum constructor and its payload type indices. */
typedef HlEnumConstructor = {
	final name:Int;
	final params:Array<Int>;
}

/** Native binding entry in a HashLink module's global function namespace. */
typedef HlNative = {
	final library:Int;
	final name:Int;
	final type:Int;
	final functionIndex:Int;
}
