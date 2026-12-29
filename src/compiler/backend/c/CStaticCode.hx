package compiler.backend.c;

import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlType;
import compiler.core.InternalError;
import std.bytes.BytesBuffer;

/** The text of one C array under construction: its rows and how many there are. */
private class CTable {
	public final text = new CText();
	public var count(default, null):Int = 0;

	public function new() {}

	/** Starts the next row and returns its position. */
	public function next():Int {
		text.add("\n\t");
		return count++;
	}

	/** Starts a row of these numbers and returns its position. */
	public function row(values:Array<Int>):Int {
		var at = next();
		for (value in values) {
			// The most negative Int is no literal of its type in C.
			if (value == -2147483648)
				text.add("-2147483647 - 1");
			else
				text.int(value);
			text.addChar(",".code);
		}
		return at;
	}

	/** Writes the array `declaration[]`. A last zero element keeps an empty table valid C. */
	public function write(buffer:CText, declaration:String, last:String):Void {
		buffer.add(declaration).add("[] = {");
		buffer.addText(text);
		buffer.add("\n\t").add(last).add("\n};\n\n");
	}
}

/** The constant objects of one type: its place in `hlc_constant_groups` and its objects in order. */
private class CConstantGroup {
	public final index:Int;
	public final type:Int;
	public final forms:Array<Int> = [];
	public var count = 0;

	public function new(index:Int, type:Int) {
		this.index = index;
		this.type = type;
	}
}

/**
 * The module's `hl_code` (`hlc_code`), in `image.c`: the types, globals, natives, functions and String constants the runtime's
 * module initialization reads (`hl_module_init_aot`). The file holds them as tables of numbers, which the entry point turns
 * into the runtime's structs (`hlc_main.c`), laid out as `hl_code_read` would have allocated them, so a start decodes no
 * bytecode. A table names a type, a string or a run of another table by its position and holds no pointer: in a
 * position-independent executable each pointer in initialized data is a relocation the loader applies at every start. The
 * structs themselves are zeroed memory. Names and String bytes stay where they are in the file.
 *
 * The rows of each kind are one table, so a large module adds no code and a fixed number of symbols.
 */
class CStaticCode {
	/** How a field of a constant object is filled from its number (`hlc_main.c`'s `hlc_fill_constants`). */
	static inline final FORM_INT = 0;

	static inline final FORM_BOOL = 1;
	static inline final FORM_CHARS = 2;
	static inline final FORM_NAME = 3;
	static inline final FORM_TYPE = 4;
	static inline final FORM_CONSTANT = 5;

	final module:CModule;
	final code:HlCode;
	final types:CTypes;

	/** The names, as UTF-16LE units with a zero after each, and by string index, the unit where one already written starts. */
	final names = new BytesBuffer();
	final nameAt:Map<Int, Int> = [];

	/** The same for the texts kept as UTF-8: String constants and natives' names. */
	final chars = new BytesBuffer();
	final charAt:Map<Int, Int> = [];

	/** The member names in the order the runtime's reader hashes them, with the hash each gets (`memberHash`). */
	final memberNames = new CTable();
	final memberHashes = new CTable();
	final hashOf:Map<Int, Int> = [];
	final hashOwners:Map<Int, Int> = [];

	// The rows `hlc_main.c` reads; the order of a row's numbers is its reader's.
	final typeLists = new CTable();
	final ints = new CTable();
	final funs = new CTable();
	final fields = new CTable();
	final protos = new CTable();
	final objects = new CTable();
	final virtuals = new CTable();
	final constructs = new CTable();
	final enums = new CTable();
	final tags = new CTable();
	final typeTable = new CTable();
	var enumOffsets = 0;

	public function new(module:CModule) {
		this.module = module;
		code = module.code;
		types = module.types;
	}

	public function write(buffer:CText):Void {
		for (index in 0...code.types.length)
			writeType(index);

		var natives = new CTable();
		for (native in code.natives)
			natives.row([
				charOffset(native.library),
				charOffset(native.name),
				native.type,
				native.functionIndex
			]);
		var constantsText = new CText();
		writeConstants(constantsText);

		CImage.words(buffer, "hlc_names", names.getBytes());
		CImage.words(buffer, "hlc_chars", chars.getBytes());
		writeStructs(buffer, "hl_type", "hlc_type_table", typeTable.count);
		writeStructs(buffer, "hl_type *", "hlc_type_lists", typeLists.count);
		writeStructs(buffer, "int", "hlc_enum_offsets", enumOffsets);
		writeStructs(buffer, "hl_type_fun", "hlc_type_funs", funs.count);
		writeStructs(buffer, "hl_obj_field", "hlc_type_fields", fields.count);
		writeStructs(buffer, "hl_obj_proto", "hlc_type_protos", protos.count);
		writeStructs(buffer, "hl_type_obj", "hlc_type_objects", objects.count);
		writeStructs(buffer, "hl_type_virtual", "hlc_type_virtuals", virtuals.count);
		writeStructs(buffer, "hl_enum_construct", "hlc_type_constructs", constructs.count);
		writeStructs(buffer, "hl_type_enum", "hlc_type_enums", enums.count);
		writeStructs(buffer, "hl_type_enum_tag", "hlc_type_tags", tags.count);
		writeStructs(buffer, "hl_native", "hlc_native_table", natives.count);
		ints.write(buffer, "int hlc_type_ints", "0");

		writeCount(buffer, "hlc_type_list_count", typeLists.count);
		typeLists.write(buffer, "const int hlc_data_type_lists", "0");
		writeRows(buffer, "types", typeTable);
		writeRows(buffer, "funs", funs);
		writeRows(buffer, "fields", fields);
		writeRows(buffer, "protos", protos);
		writeRows(buffer, "objects", objects);
		writeRows(buffer, "virtuals", virtuals);
		writeRows(buffer, "constructs", constructs);
		writeRows(buffer, "enums", enums);
		writeRows(buffer, "tags", tags);
		writeRows(buffer, "natives", natives);
		writeZeroed(buffer);

		writeCount(buffer, "hlc_member_count", memberNames.count);
		memberNames.write(buffer, "const int hlc_member_names", "0");
		memberHashes.write(buffer, "const int hlc_member_hashes", "0");

		buffer.addText(constantsText);
		writeLifetimes(buffer);

		buffer.add("hl_code hlc_code = {\n");
		buffer.add('\t.version = ${HlCode.VERSION},\n\t.entrypoint = ${code.entryPoint},\n');
		buffer.add('\t.ntypes = ${code.types.length},\n\t.types_capacity = ${code.types.length},\n');
		buffer.add('\t.nglobals = ${code.globals.length},\n\t.globals_capacity = ${code.globals.length},\n');
		buffer.add('\t.nnatives = ${code.natives.length},\n');
		buffer.add('\t.nfunctions = ${code.functions.length},\n\t.functions_capacity = ${code.functions.length},\n');
		buffer.add("\t.types = hlc_type_table,\n\t.globals = hlc_global_types,\n");
		buffer.add("\t.natives = hlc_native_table,\n\t.functions = hlc_function_table\n};\n\n");
	}

	/** The zeroed memory of `count` elements the entry point fills; one more keeps an empty array valid C. */
	static function writeStructs(buffer:CText, type:String, name:String, count:Int):Void
		buffer.add('$type $name[${count + 1}];\n');

	static function writeCount(buffer:CText, name:String, count:Int):Void
		buffer.add('const int $name = $count;\n');

	/** The table `hlc_data_NAME` and its number of rows, `hlc_data_NAME_count`. */
	static function writeRows(buffer:CText, name:String, table:CTable):Void {
		writeCount(buffer, 'hlc_data_${name}_count', table.count);
		table.write(buffer, 'const int hlc_data_$name', "0");
	}

	/**
	 * The functions and the global types, zero in the file, with the indices the entry point fills them from: most of a
	 * function's struct is zero.
	 */
	function writeZeroed(buffer:CText):Void {
		var functions = new CTable(), globals = new CTable();
		for (fn in code.functions)
			functions.row([fn.functionIndex, fn.type]);
		for (type in code.globals)
			globals.row([type]);
		writeStructs(buffer, "hl_function", "hlc_function_table", code.functions.length);
		writeStructs(buffer, "hl_type *", "hlc_global_types", code.globals.length);
		functions.write(buffer, "const int hlc_function_indices", "-1");
		globals.write(buffer, "const int hlc_global_type_indices", "-1");
	}

	/** Where the UTF-16 text of string `index` starts in `hlc_names`, in units. */
	function nameUnit(index:Int):Int {
		var known = nameAt.get(index);
		if (known != null)
			return known;
		var unit = names.length >> 1;
		for (value in code.strings[index].utf16Units()) {
			names.addByte(value & 255);
			names.addByte((value >> 8) & 255);
		}
		names.addByte(0);
		names.addByte(0);
		nameAt.set(index, unit);
		return unit;
	}

	/** Where the UTF-8 text of string `index` starts in `hlc_chars`. */
	function charOffset(index:Int):Int {
		var at = charAt.get(index);
		if (at == null) {
			at = chars.length;
			chars.addString(code.strings[index]);
			chars.addByte(0);
			charAt.set(index, at);
		}
		return at;
	}

	/**
	 * The hash of member name `index`, as `hl_hash_gen` computes it: the runtime moves a name whose hash another has to the
	 * next free one, in the order the names are first hashed, which `hlc_member_names` keeps. The entry point registers each
	 * and checks it got this hash.
	 */
	function memberHash(index:Int):Int {
		var known = hashOf.get(index);
		if (known != null)
			return known;
		var hash = 0;
		for (value in code.strings[index].utf16Units()) {
			if (value == 0)
				break;
			hash = 223 * hash + value;
		}
		hash %= 0x1FFFFF7B;
		while (hashOwners.exists(hash))
			hash++;
		hashOwners.set(hash, index);
		hashOf.set(index, hash);
		memberNames.row([nameUnit(index)]);
		memberHashes.row([hash]);
		return hash;
	}

	/** The start in the type lists of the types `list`. */
	function typeList(list:Array<Int>):Int {
		var start = typeLists.count;
		for (type in list)
			typeLists.row([type]);
		return start;
	}

	/** The start in `hlc_type_ints` of the numbers `list`. */
	function intList(list:Array<Int>):Int {
		var start = ints.count;
		for (value in list)
			ints.row([value]);
		return start;
	}

	function objectFields(list:Array<compiler.backend.hl.HlCode.HlObjectField>):Int {
		var start = fields.count;
		for (field in list) {
			var hash = memberHash(field.name);
			fields.row([nameUnit(field.name), field.type, hash]);
		}
		return start;
	}

	/** A type's row: its kind, class id and the value of the union of `hl_type`, which the kind says how to read. */
	function writeType(index:Int):Void {
		var classId = -1,
			value = switch code.types[index] {
				case Simple(_): 0;
				case Flavored(_, kind): (kind:Int);
				case Parameterized(_, parameter): parameter;
				case Abstract(name): nameUnit(name);
				case Function(arguments, result), Method(arguments, result):
					var args = typeList(arguments);
					funs.row([args, arguments.length, result]);
				case Object(name, base, global, own, methods, bindings, id, interfaces):
					classId = id;
					object(name, base, global, own, methods, bindings, interfaces);
				case Structure(name, global, own, methods, bindings, interfaces):
					object(name, -1, global, own, methods, bindings, interfaces);
				case Virtual(name, own):
					var members = objectFields(own);
					virtuals.row([members, own.length, nameUnit(name)]);
				case Enum(name, global, constructors):
					var start = constructs.count;
					for (constructor in constructors) {
						var params = typeList(constructor.params);
						constructs.row([nameUnit(constructor.name), constructor.params.length, params]);
						enumOffsets += constructor.params.length;
					}
					enums.row([nameUnit(name), constructors.length, start, global]);
				case EnumTag(boxedType, cacheGlobals):
					var cache = intList(cacheGlobals);
					tags.row([boxedType, cacheGlobals.length, cache]);
			};
		typeTable.row([(types.kind(index):Int), classId, value]);
	}

	/** The row of the object description of an object or struct type. A base of -1 is none, a global of 0 none. */
	function object(name:Int, base:Int, global:Int, own:Array<compiler.backend.hl.HlCode.HlObjectField>,
			methods:Array<compiler.backend.hl.HlCode.HlObjectMethod>, bindings:Array<Int>,
			interfaces:Array<Int>):Int {
		var members = objectFields(own), prototypes = protos.count;
		for (method in methods) {
			var hash = memberHash(method.name);
			protos.row([nameUnit(method.name), method.functionIndex, method.prototype, hash]);
		}
		var bound = intList(bindings),
			implemented = typeList(interfaces);
		return objects.row([
			own.length,
			methods.length,
			bindings.length >> 1,
			nameUnit(name),
			base,
			members,
			prototypes,
			bound,
			global,
			interfaces.length,
			implemented
		]);
	}

	/**
	 * The constant objects: zeroed structs, an array per type, and the numbers the entry point fills each one's fields from,
	 * in the order of the constants. It then stores each in its global before the module is initialized, so the runtime neither
	 * builds it nor roots the global.
	 */
	function writeConstants(buffer:CText):Void {
		var written:Map<Int, Int> = [];
		var groups:Array<CConstantGroup> = [], groupOf:Map<Int, CConstantGroup> = [];
		var rows = new CTable(), constantGlobals = new CTable();
		for (position in 0...code.constants.length) {
			var constant = code.constants[position], type = code.globals[constant.global];
			var own = switch code.types[type] {
				case Object(_, base, _, own, _, _, _, _) if (base < 0): own;
				default: throw new InternalError('C backend: constant of HashLink type $type, which is not a base class');
			};
			// The runtime's test for a String stored as UTF-8 (`hl_is_string_type`): its first field's bytes are the UTF-8 text.
			var utf8String = types.typeName(type) == "String" && own.length == 4;
			var group = groupOf.get(type), fresh = group == null;
			if (group == null) {
				group = new CConstantGroup(groups.length, type);
				groups.push(group);
				groupOf.set(type, group);
			}
			group.count++;
			var values = [group.index];
			for (field in types.fields(type)) {
				if (types.isVoid(field.type))
					continue;
				var index = field.index < constant.fields.length ? constant.fields[field.index] : -1;
				var form:Int, value:Int;
				switch types.kind(field.type) {
					case I32:
						form = FORM_INT;
						value = index < 0 ? 0 : code.ints[index];
					case Bool:
						form = FORM_BOOL;
						value = index > 0 ? 1 : 0;
					case Bytes:
						form = utf8String && field.index == 0 ? FORM_CHARS : FORM_NAME;
						value = index < 0 ? -1 : (form == FORM_CHARS ? charOffset(index) : nameUnit(index));
					case Type:
						form = FORM_TYPE;
						value = index;
					default:
						if (!types.isPointer(field.type))
							throw new InternalError('C backend: unsupported constant field of HashLink type ${field.type}');
						form = FORM_CONSTANT;
						// The global's value when this constant is built: an earlier constant, or nothing yet.
						value = index < 0 ? -1 : written.get(index) ?? -1;
				}
				if (fresh)
					group.forms.push(form);
				values.push(value);
			}
			if (values.length == 1 && types.fields(type).length > 0)
				throw new InternalError('C backend: constant of HashLink type $type has no storage');
			rows.row(values);
			written.set(constant.global, position);
			constantGlobals.row([constant.global]);
		}

		// Each group: its type, its struct's size, its number of fields, then each field's offset and form.
		var descriptions = new CTable(), starts = new CTable(), numbers = 0;
		for (group in groups) {
			var structName = types.structName(group.type, null);
			buffer.add('static struct $structName hlc_constants_${group.index}[${group.count}];\n');
			starts.row([numbers]);
			descriptions.next();
			descriptions.text.int(group.type).add(',(int)sizeof(struct $structName),').int(group.forms.length).add(",");
			var at = 0;
			for (field in types.fields(group.type)) {
				if (types.isVoid(field.type))
					continue;
				descriptions.text
					.add('(int)offsetof(struct $structName,f')
					.int(field.index)
					.add("),")
					.int(group.forms[at++])
					.add(",");
			}
			numbers += 3 + group.forms.length * 2;
		}
		// Where each group's next object goes.
		writeStructs(buffer, "char *", "hlc_constant_next", groups.length);
		buffer.add("void hlc_constant_bases( void ) {\n");
		for (group in groups)
			buffer.add('\thlc_constant_next[${group.index}] = (char*)hlc_constants_${group.index};\n');
		buffer.add("}\n");
		descriptions.write(buffer, "const int hlc_constant_groups", "0");
		starts.write(buffer, "const int hlc_constant_group_starts", "0");
		writeCount(buffer, "hlc_constant_count", code.constants.length);
		writeStructs(buffer, "void *", "hlc_constant_objects", code.constants.length);
		rows.write(buffer, "const int hlc_constant_rows", "0");
		constantGlobals.write(buffer, "const int hlc_constant_globals", "-1");
	}

	/** The lifetime groups of types (docs/adr/0037), which the entry point turns into the owners `hl_code` holds. */
	function writeLifetimes(buffer:CText):Void {
		var groupNames = new CTable(), sizes = new CTable(), members = new CTable();
		for (entry in code.typeLifetimes) {
			groupNames.next();
			groupNames.text.add(CModule.quote(entry.group)).add(",");
			sizes.next();
			sizes.text.int(entry.types.length).add(",");
			for (type in entry.types) {
				members.next();
				members.text.int(type).add(",");
			}
		}
		buffer.add('const int hlc_lifetime_count = ${groupNames.count};\n');
		groupNames.write(buffer, "const char *const hlc_lifetime_names", "NULL");
		sizes.write(buffer, "const int hlc_lifetime_sizes", "0");
		members.write(buffer, "const int hlc_lifetime_types", "0");
	}
}
