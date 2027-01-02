package compiler.backend.c;

import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlType;
import compiler.backend.hl.HlType.HlValueKind;
import compiler.core.InternalError;
import runtime.ValueText;

/** A field of an object type as C sees it: flattened from the base down, so `index` is HashLink's field index. */
typedef HlcField = {
	final index:Int;
	final name:String;

	/** The field's name in its struct (`CSourceNames`): the Haxe name, numbered where C or another field has it. */
	final cName:String;
	final type:Int;
}

/**
 * What one C text names that needs a declaration or a definition elsewhere, by table position: the structs, type descriptors,
 * globals, natives, inline allocation descriptors and generated functions (by slot). A file's declarations are made from it.
 */
class HlcUsage {
	public final structs:Map<Int, Bool> = [];
	public final types:Map<Int, Bool> = [];
	public final globals:Map<Int, Bool> = [];
	public final natives:Map<Int, Bool> = [];
	public final allocations:Map<Int, Bool> = [];
	public final functions:Map<Int, Bool> = [];
	public var memberNames:Bool = false;

	public function new() {}
}

/**
 * The C view of a HashLink module's type table (docs/design/AOT_BACKEND.md): a C type per HashLink type, a struct per object
 * type laid out as `hl_get_obj_rt` lays it out, and the offsets `hl_module_alloc` gives globals. Nothing here decides a
 * layout: the type table the HashLink assembly made does, and the generated image checks these offsets against the
 * runtime's at startup.
 */
class CTypes {
	final code:HlCode;
	var fieldCache:Map<Int, Array<HlcField>> = [];

	/** Each object type's struct name (`nameStructs`), settled before any C is written; null while the functions are collected. */
	public var structNames(default, null):Null<Array<String>> = null;

	/** The C type of a pointer to each struct of `structNames`. */
	var structPointers:Array<String> = [];

	public function new(code:HlCode)
		this.code = code;

	/** Settles the structs' names, by type, optionally reusing precomputed pointer types (`name + "*"`). */
	public function nameStructs(names:Array<String>, ?pointers:Array<String>):Void {
		structNames = names;
		structPointers = pointers ?? [for (name in names) name + "*"];
	}

	public function kind(index:Int):HlType
		return switch code.types[index] {
			case Simple(kind) | Flavored(kind, _): kind;
			case EnumTag(_, _): HlType.EnumTag;
			case Parameterized(kind, _): kind;
			case Abstract(_): HlType.Abstract;
			case Function(_, _): HlType.Fun;
			case Method(_, _): HlType.Method;
			case Object(_, _, _, _, _, _, _, _): HlType.Obj;
			case Structure(_, _, _, _, _, _): HlType.Struct;
			case Virtual(_, _): HlType.Virtual;
			case Enum(_, _, _): HlType.Enum;
		};

	/** The type `Null<T>`, `Ref<T>` or `Packed<T>` wraps. */
	public function parameter(index:Int):Int
		return switch code.types[index] {
			case Parameterized(_, parameter): parameter;
			default: throw new InternalError('HashLink type $index has no parameter');
		};

	/** The C type a value of type `index` is held in, recording the structs it names in `target`. */
	public function cType(index:Int, target:Null<HlcUsage>):String
		return switch code.types[index] {
			case Object(_, _, _, _, _, _, _, _), Structure(_, _, _, _, _, _):
				// Records the struct, and checks that it has a name.
				structName(index, target);
				structPointers[index];
			case Parameterized(Ref, parameter): cType(parameter, target) + "*";
			case Parameterized(Packed, parameter): "struct " + structName(parameter, target);
			// A signed byte or short reads as its value: a caller widening a result, or a field read, sign-extends it.
			case Flavored(HlType.Ui8, HlValueKind.Signed): "signed char";
			case Flavored(HlType.Ui16, HlValueKind.Signed): "short";
			default: kindType(kind(index));
		};

	public static function kindType(kind:HlType):String
		return switch kind {
			case Void: "void";
			case Ui8: "unsigned char";
			case Ui16: "unsigned short";
			case I32, EnumTag: "int";
			case I64, Guid: "int64";
			case F32: "float";
			case F64: "double";
			case Bool: "bool";
			case Bytes: "vbyte*";
			case Dyn, Null: "vdynamic*";
			case Fun: "vclosure*";
			case Array: "varray*";
			case Type: "hl_type*";
			case Virtual: "vvirtual*";
			case DynObj: "vdynobj*";
			case Enum: "venum*";
			case Abstract, Method, Ref: "void*";
			case Obj, Struct, Packed: throw new InternalError('HashLink kind $kind has no C type of its own');
		};

	/** Whether a value of type `index` is a pointer the collector follows. */
	public function isPointer(index:Int):Bool
		return switch kind(index) {
			case Void, Ui8, Ui16, I32, I64, F32, F64, Bool, Guid, EnumTag, Packed: false;
			default: true;
		};

	public function isVoid(index:Int):Bool
		return kind(index) == Void;

	/** `hl_type_size`: the bytes a value of type `index` takes in a global, a field or an array. */
	public function size(index:Int):Int
		return switch kind(index) {
			case Void, Packed: 0;
			case Ui8, Bool: 1;
			case Ui16: 2;
			case I32, F32, EnumTag: 4;
			case I64, F64, Guid: 8;
			default: 8;
		};

	/** The struct of object type `index`, recorded in `target` as one the text being written names. */
	public function structName(index:Int, target:Null<HlcUsage>):String {
		var names = structNames;
		if (names == null)
			throw new InternalError('C backend: struct of HashLink type $index named before the names were settled');
		if (index >= names.length)
			throw new InternalError('C backend: struct of HashLink type $index interned after the names were settled');
		if (target != null)
			target.structs.set(index, true);
		return names[index];
	}

	/** The object type a struct type's base is, or -1. */
	public function base(index:Int):Int
		return switch code.types[index] {
			case Object(_, base, _, _, _, _, _, _): base;
			default: -1;
		};

	public function typeName(index:Int):String
		return switch code.types[index] {
			case Object(name, _, _, _, _, _, _, _), Structure(name, _, _, _, _, _), Virtual(name, _), Enum(name, _, _),
				Abstract(name): code.strings[name];
			default: ValueText.of(kind(index));
		};

	/**
	 * Flattens the fields of every object and structure type once the type table is final (`CModule.settleNames`), so
	 * `fields` only reads the cache and lowering may run on several threads. When `reused` is provided for an identical type
	 * table, shares its immutable flattened field map directly.
	 */
	public function populateFieldCache(?reused:Map<Int, Array<HlcField>>):Void {
		if (reused != null) {
			fieldCache = reused;
			return;
		}
		for (index in 0...code.types.length)
			switch code.types[index] {
				case Object(_, _, _, _, _, _, _, _), Structure(_, _, _, _, _, _):
					flatten(index);
				default:
			}
	}

	/** The populated field cache, immutable once `populateFieldCache` returns. */
	public function currentFieldCache():Map<Int, Array<HlcField>>
		return fieldCache;

	/** Whether two flattened field caches hold identical fields for every type index. */
	public static function sameFieldCache(left:Map<Int, Array<HlcField>>, right:Map<Int, Array<HlcField>>):Bool {
		var count = 0;
		for (typeIndex => leftFields in left) {
			count++;
			var rightFields = right.get(typeIndex);
			if (rightFields == null || leftFields.length != rightFields.length)
				return false;
			for (i in 0...leftFields.length) {
				var a = leftFields[i], b = rightFields[i];
				if (a.index != b.index || a.type != b.type || a.name != b.name || a.cName != b.cName)
					return false;
			}
		}
		for (_ in right.keys())
			count--;
		return count == 0;
	}

	/** Every field of object type `index`, its bases' first (`populateFieldCache`). */
	public function fields(index:Int):Array<HlcField> {
		var cached = fieldCache.get(index);
		if (cached == null)
			throw new InternalError('C backend: fields of HashLink type $index were not populated before lowering');
		return cached;
	}

	function flatten(index:Int):Array<HlcField> {
		var cached = fieldCache.get(index);
		if (cached != null)
			return cached;
		var result:Array<HlcField> = [];
		var own = switch code.types[index] {
			case Object(_, base, _, own, _, _, _, _):
				if (base >= 0)
					result = flatten(base).copy();
				own;
			case Structure(_, _, own, _, _, _):
				own;
			default:
				throw new InternalError('HashLink type $index is not an object');
		}
		// The header's and the empty struct's members, then the bases' fields, which keep the names they have there.
		var taken:Map<String, Bool> = ["t" => true, "empty" => true];
		for (field in result)
			taken.set(field.cName, true);
		for (field in own) {
			var name = code.strings[field.name];
			result.push({
				index: result.length,
				name: name,
				// A field of the runtime's own without a name is numbered.
				cName: CSourceNames.unique(name.isEmpty() ? 'f${result.length}' : CSourceNames.identifier(name), taken,
					false),
				type: field.type
			});
		}
		fieldCache.set(index, result);
		return result;
	}

	/** The function type of a method of object type `index` named `name`, in it or a base, or -1 when it has none. */
	public function methodFunction(index:Int, name:String):Int {
		var current = index;
		while (current >= 0) {
			switch code.types[current] {
				case Object(_, base, _, _, methods, _, _, _):
					for (method in methods)
						if (code.strings[method.name] == name)
							return method.functionIndex;
					current = base;
				default:
					return -1;
			}
		}
		return -1;
	}

	/**
	 * The struct definitions of object types `indices` (each a struct type), an inline (packed) field's struct before the struct
	 * that holds it, which is then defined too. Fields are flattened from the base down: `hl_get_obj_rt` starts a subclass's
	 * fields right after its base's last one, with none of the tail padding a nested base struct would add. The structs the
	 * fields point to need only their typedefs. The structs they name are recorded in `target`.
	 */
	public function structDefinitions(indices:Array<Int>, buffer:CText, target:Null<HlcUsage>):Void {
		var written:Map<Int, Bool> = [];
		function write(index:Int):Void {
			if (written.exists(index))
				return;
			written.set(index, true);
			var objectFields = fields(index);
			for (field in objectFields)
				if (kind(field.type) == Packed)
					write(parameter(field.type));
			buffer.add("struct ").add(structName(index, target)).add(" { /* ").add(typeName(index)).add(" */\n");
			var empty = kind(index) != Obj;
			if (!empty)
				buffer.add("\thl_type *t;\n");
			for (field in objectFields)
				if (!isVoid(field.type)) {
					buffer.add("\t").add(cType(field.type, target)).add(" ").add(field.cName).add(";");
					if (field.cName != field.name)
						buffer.add(" /* ").add(field.name).add(" */");
					buffer.add("\n");
					empty = false;
				}
			// A struct with no fields takes a byte, as `hl_get_obj_rt` gives it: C has no empty struct.
			if (empty)
				buffer.add("\tunsigned char empty;\n");
			buffer.add("};\n");
		}
		for (index in indices)
			write(index);
	}

	/** Records in `target` the structs that `structDefinitions` of `indices` will name. */
	public function nameFields(indices:Array<Int>, target:HlcUsage):Void {
		var visited:Map<Int, Bool> = [];
		function visit(index:Int):Void {
			if (visited.exists(index))
				return;
			visited.set(index, true);
			structName(index, target);
			for (field in fields(index)) {
				if (kind(field.type) == Packed)
					visit(parameter(field.type));
				if (!isVoid(field.type))
					cType(field.type, target);
			}
		}
		for (index in indices)
			visit(index);
	}

	public function isObject(index:Int):Bool
		return switch code.types[index] {
			case Object(_, _, _, _, _, _, _, _), Structure(_, _, _, _, _, _): true;
			default: false;
		};

	/** The byte offset of each global in the module's global data, by `hl_module_alloc`'s rule: each aligned to its own size. */
	public function globalOffsets():Array<Int> {
		var offsets:Array<Int> = [], position = 0;
		for (global in code.globals) {
			var size = size(global);
			if (size > 0)
				position += (-position) & (size - 1);
			offsets.push(position);
			position += size;
		}
		return offsets;
	}

	/** The argument types of function type `index`. */
	public function arguments(index:Int):Array<Int>
		return switch code.types[index] {
			case Function(arguments, _), Method(arguments, _): arguments;
			default: throw new InternalError('HashLink type $index is not a function type');
		};

	/** The result type of function type `index`. */
	public function result(index:Int):Int
		return switch code.types[index] {
			case Function(_, result), Method(_, result): result;
			default: throw new InternalError('HashLink type $index is not a function type');
		};

	/** The argument and result types of function type `index`. */
	public function signature(index:Int):{arguments:Array<Int>, result:Int} return switch code.types[index] {
		case Function(arguments, result), Method(arguments, result): {arguments: arguments, result: result};
		default: throw new InternalError('HashLink type $index is not a function type');
	};
}
