package compiler.backend.c;

import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlType;
import compiler.core.InternalError;
import haxe.io.BytesBuffer;

/** The text of one C array under construction: its elements and how many there are. */
private class CTable {
	public final text = new CText();
	public var count(default, null):Int = 0;

	public function new() {}

	/** Starts the next element and returns its position. */
	public function next():Int {
		text.add("\n\t");
		return count++;
	}

	/** Writes the array `declaration[]`. A last zero element keeps an empty table valid C. */
	public function write(buffer:CText, declaration:String, last:String):Void {
		buffer.add(declaration).add("[] = {");
		buffer.addText(text);
		buffer.add("\n\t").add(last).add("\n};\n\n");
	}
}

/**
 * The module's `hl_code` as C data (`hlc_code`), in `image.c`: the types, globals, natives, functions and String constants
 * the runtime's module initialization reads (`hl_module_init_aot`), laid out as `hl_code_read` would have allocated them, so
 * a program's start decodes and allocates nothing. What the runtime writes into them (a type's runtime description,
 * its module, a method's class) is why they are data and not `const`; names and String bytes are `const`.
 *
 * Arrays the structs point into are one table per element type, so a large module adds no code and a fixed number of symbols.
 */
class CStaticCode {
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

	/** The address of type `type` in the type table. */
	public static function typeAddress(type:Int):String
		return '&hlc_type_table[$type]';

	public function write(buffer:CText):Void {
		for (index in 0...code.types.length)
			writeType(index);

		var natives = new CTable();
		for (native in code.natives) {
			natives.next();
			natives.text.add("{")
				.add(charPointer(native.library))
				.add(",")
				.add(charPointer(native.name))
				.add(",")
				.add(typeAddress(native.type))
				.add(",")
				.int(native.functionIndex)
				.add("},");
		}
		var constants = new CTable(), constantGlobals = new CTable(), objectsText = new CText();
		writeConstants(objectsText, constants, constantGlobals);

		CImage.words(buffer, "hlc_names", names.getBytes());
		CImage.words(buffer, "hlc_chars", chars.getBytes());
		buffer.add("extern hl_type hlc_type_table[];\n\n");
		typeLists.write(buffer, "hl_type *hlc_type_lists", "NULL");
		ints.write(buffer, "int hlc_type_ints", "0");
		buffer.add('int hlc_enum_offsets[${enumOffsets + 1}];\n\n');
		funs.write(buffer, "hl_type_fun hlc_type_funs", "{0}");
		fields.write(buffer, "hl_obj_field hlc_type_fields", "{0}");
		protos.write(buffer, "hl_obj_proto hlc_type_protos", "{0}");
		objects.write(buffer, "hl_type_obj hlc_type_objects", "{0}");
		virtuals.write(buffer, "hl_type_virtual hlc_type_virtuals", "{0}");
		constructs.write(buffer, "hl_enum_construct hlc_type_constructs", "{0}");
		enums.write(buffer, "hl_type_enum hlc_type_enums", "{0}");
		tags.write(buffer, "hl_type_enum_tag hlc_type_tags", "{0}");
		typeTable.write(buffer, "hl_type hlc_type_table", "{0}");
		natives.write(buffer, "hl_native hlc_native_table", "{0}");
		writeZeroed(buffer);

		buffer.add('const int hlc_member_count = ${memberNames.count};\n');
		memberNames.write(buffer, "const int hlc_member_names", "0");
		memberHashes.write(buffer, "const int hlc_member_hashes", "0");

		buffer.addText(objectsText);
		buffer.add('const int hlc_constant_count = ${constants.count};\n');
		constants.write(buffer, "void *const hlc_constant_objects", "NULL");
		constantGlobals.write(buffer, "const int hlc_constant_globals", "-1");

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

	/**
	 * The functions and the global types, zero in the file, with the indices the entry point fills them from: most of a
	 * function's struct is zero, and either table's pointers would each be a relocation at load.
	 */
	function writeZeroed(buffer:CText):Void {
		var functions = new CTable(), globals = new CTable();
		for (fn in code.functions) {
			functions.next();
			functions.text.int(fn.functionIndex).add(",").int(fn.type).add(",");
		}
		for (type in code.globals) {
			globals.next();
			globals.text.int(type).add(",");
		}
		buffer.add('hl_function hlc_function_table[${code.functions.length + 1}];\n');
		buffer.add('hl_type *hlc_global_types[${code.globals.length + 1}];\n');
		functions.write(buffer, "const int hlc_function_indices", "-1");
		globals.write(buffer, "const int hlc_global_type_indices", "-1");
	}

	/** A pointer to the UTF-16 text of string `index`. */
	function namePointer(index:Int):String
		return '(const uchar*)hlc_names+${nameUnit(index)}';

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

	/** A pointer to the UTF-8 text of string `index`. */
	function charPointer(index:Int):String {
		var at = charAt.get(index);
		if (at == null) {
			at = chars.length;
			chars.addString(code.strings[index]);
			chars.addByte(0);
			charAt.set(index, at);
		}
		return '(char*)hlc_chars+$at';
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
		memberNames.next();
		memberNames.text.int(nameUnit(index)).add(",");
		memberHashes.next();
		memberHashes.text.int(hash).add(",");
		return hash;
	}

	/** A pointer to the types `list` in the type lists, or NULL for none. */
	function typeList(list:Array<Int>):String {
		if (list.length == 0)
			return "NULL";
		var start = typeLists.count;
		for (type in list) {
			typeLists.next();
			typeLists.text.add(typeAddress(type)).add(",");
		}
		return 'hlc_type_lists+$start';
	}

	function intList(list:Array<Int>):String {
		if (list.length == 0)
			return "NULL";
		var start = ints.count;
		for (value in list) {
			ints.next();
			ints.text.int(value).add(",");
		}
		return 'hlc_type_ints+$start';
	}

	/** A module's global by its index plus one, which the runtime's initialization turns into the global's address. */
	static function globalValue(global:Int):String
		return global == 0 ? "NULL" : '(void**)$global';

	function objectFields(list:Array<compiler.backend.hl.HlCode.HlObjectField>):String {
		if (list.length == 0)
			return "NULL";
		var start = fields.count;
		for (field in list) {
			var hash = memberHash(field.name);
			fields.next();
			fields.text.add("{")
				.add(namePointer(field.name))
				.add(",")
				.add(typeAddress(field.type))
				.add(",")
				.int(hash)
				.add("},");
		}
		return 'hlc_type_fields+$start';
	}

	function writeType(index:Int):Void {
		var classId = -1,
			value = switch code.types[index] {
				case Simple(_): "";
				case Flavored(_, kind): '.value_kind=${(kind : Int)}';
				case Parameterized(_, parameter): '.tparam=${typeAddress(parameter)}';
				case Abstract(name): '.abs_name=${namePointer(name)}';
				case Function(arguments, result), Method(arguments, result):
					var args = typeList(arguments), at = funs.next();
					funs.text.add('{$args,${typeAddress(result)},${arguments.length}},');
					'.fun=hlc_type_funs+$at';
				case Object(name, base, global, own, methods, bindings, id, interfaces):
					classId = id;
					'.obj=${object(name, base, global, own, methods, bindings, interfaces)}';
				case Structure(name, global, own, methods, bindings, interfaces):
					'.obj=${object(name, -1, global, own, methods, bindings, interfaces)}';
				case Virtual(name, own):
					var members = objectFields(own), at = virtuals.next();
					virtuals.text.add('{$members,${own.length},0,NULL,NULL,${namePointer(name)}},');
					'.virt=hlc_type_virtuals+$at';
				case Enum(name, global, constructors):
					var start = constructs.count;
					for (constructor in constructors) {
						var params = typeList(constructor.params);
						constructs.next();
						constructs.text
							.add('{${namePointer(constructor.name)},${constructor.params.length},$params,0,0,hlc_enum_offsets+$enumOffsets},');
						enumOffsets += constructor.params.length;
					}
					var at = enums.next();
					enums.text
						.add('{${namePointer(name)},${constructors.length},hlc_type_constructs+$start,${globalValue(global)}},');
					'.tenum=hlc_type_enums+$at';
				case EnumTag(boxedType, cacheGlobals):
					var cache = intList(cacheGlobals), at = tags.next();
					tags.text.add('{${typeAddress(boxedType)},${cacheGlobals.length},$cache,NULL},');
					'.tenumtag=hlc_type_tags+$at';
			};
		typeTable.next();
		typeTable.text.add("{").int((types.kind(index):Int)).add(",").int(classId);
		if (value != "")
			typeTable.text.add(",{").add(value).add("}");
		typeTable.text.add("},");
	}

	/** The object description of an object or struct type, and its place in the table. */
	function object(name:Int, base:Int, global:Int, own:Array<compiler.backend.hl.HlCode.HlObjectField>,
			methods:Array<compiler.backend.hl.HlCode.HlObjectMethod>, bindings:Array<Int>,
			interfaces:Array<Int>):String {
		var members = objectFields(own), prototypes = "NULL";
		if (methods.length > 0) {
			prototypes = 'hlc_type_protos+${protos.count}';
			for (method in methods) {
				var hash = memberHash(method.name);
				protos.next();
				protos.text.add('{${namePointer(method.name)},${method.functionIndex},${method.prototype},$hash},');
			}
		}
		var bound = intList(bindings),
			implemented = typeList(interfaces),
			at = objects.next();
		objects.text.add('{${own.length},${methods.length},${bindings.length >> 1},${namePointer(name)},');
		objects.text.add(base < 0 ? "NULL" : typeAddress(base));
		objects.text
			.add(',$members,$prototypes,$bound,${globalValue(global)},NULL,NULL,${interfaces.length},$implemented},');
		return 'hlc_type_objects+$at';
	}

	/**
	 * The constant objects, each an initialized struct of its type, which the entry point stores in its global before the
	 * module is initialized, so the runtime neither builds it nor roots the global.
	 */
	function writeConstants(objectsText:CText, constants:CTable, constantGlobals:CTable):Void {
		var written:Map<Int, Int> = [];
		for (position in 0...code.constants.length) {
			var constant = code.constants[position], type = code.globals[constant.global];
			var own = switch code.types[type] {
				case Object(_, base, _, own, _, _, _, _) if (base < 0): own;
				default: throw new InternalError('C backend: constant of HashLink type $type, which is not a base class');
			};
			// The runtime's test for a String stored as UTF-8 (`hl_is_string_type`): its first field's bytes are the UTF-8 text.
			var utf8String = types.typeName(type) == "String" && own.length == 4;
			var structName = types.structName(type, null);
			objectsText.add('static struct $structName hlc_constant_$position = {${typeAddress(type)}');
			var values = 0;
			for (field in types.fields(type)) {
				if (types.isVoid(field.type))
					continue;
				objectsText.add(",");
				values++;
				if (field.index >= constant.fields.length) {
					objectsText.add("0");
					continue;
				}
				var index = constant.fields[field.index], cType = types.cType(field.type, null);
				switch types.kind(field.type) {
					case I32:
						var value = code.ints[index];
						objectsText.add(value == -2147483648 ? "(-2147483647 - 1)" : Std.string(value));
					case Bool:
						objectsText.add(index != 0 ? "1" : "0");
					case Bytes:
						objectsText.add('($cType)(')
							.add(utf8String && field.index == 0 ? charPointer(index) : namePointer(index))
							.add(")");
					case Type:
						objectsText.add(typeAddress(index));
					default:
						if (!types.isPointer(field.type))
							throw new InternalError('C backend: unsupported constant field of HashLink type ${field.type}');
						// The global's value when this constant is built: an earlier constant, or nothing yet.
						var earlier = written.get(index);
						objectsText.add(earlier == null ? "0" : '($cType)&hlc_constant_$earlier');
				}
			}
			if (values == 0 && types.fields(type).length > 0)
				throw new InternalError('C backend: constant of HashLink type $type has no storage');
			objectsText.add("};\n");
			written.set(constant.global, position);
			constants.next();
			constants.text.add('&hlc_constant_$position,');
			constantGlobals.next();
			constantGlobals.text.int(constant.global).add(",");
		}
		objectsText.add("\n");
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
