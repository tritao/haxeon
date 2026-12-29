package compiler.backend.c;

import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlFunction;
import compiler.backend.hl.HlWriter;
import compiler.core.InternalError;

/**
 * `image.c` of a C build (docs/design/AOT_BACKEND.md): the module image the runtime builds its types, globals, natives and
 * constants from, the slot table, the generated functions by C name, the call trampolines, the tables the entry point fills
 * the files' pointers from, and the layouts the runtime checks. It is written last, from the tables of `module` once every
 * function is written, and is the one file that depends on table positions.
 */
class CImage {
	/** Room for what a small program's image file holds beside its image. */
	static inline final RESERVED_BYTES = 65536;

	final module:CModule;
	final code:HlCode;
	final types:CTypes;

	public function new(module:CModule) {
		this.module = module;
		code = module.code;
		types = module.types;
	}

	/** What the text `write` writes names: every generated function, and the struct of every object type with a field. */
	public function named():CTypes.HlcUsage {
		var usage = new CTypes.HlcUsage();
		for (slot in 0...module.slotTypes.length)
			if (module.slotTypes[slot] >= 0 && !module.native[slot])
				usage.functions.set(slot, true);
		for (index in 0...code.types.length)
			if (types.isObject(index))
				for (field in types.fields(index))
					if (!types.isVoid(field.type)) {
						usage.structs.set(index, true);
						break;
					}
		return usage;
	}

	/** The C calling shape of a value of type `type`, one letter of a trampoline's key; `hlc_main.c` spells it the same. */
	function shapeCode(type:Int):String
		return switch types.kind(type) {
			case Void: "v";
			case Bool: "b";
			case Ui8: "c";
			case Ui16: "s";
			case I32, EnumTag: "i";
			case I64, Guid: "l";
			case F32: "f";
			case F64: "d";
			default: "p";
		};

	static function shapeType(code:String):String
		return switch code {
			case "v": "void";
			case "b": "bool";
			case "c": "unsigned char";
			case "s": "unsigned short";
			case "i": "int";
			case "l": "int64";
			case "f": "float";
			case "d": "double";
			default: "void*";
		};

	/**
	 * The trampolines the runtime calls compiled functions through, and wraps closures in, which the JIT would make
	 * (`hl_setup.static_call`, `get_wrapper`): one pair per C calling shape of the program's function types, and of each with
	 * its first argument bound, keyed by the result's shape and the arguments' (`hlc_signatures`, in key order).
	 */
	function trampolines(buffer:CText):Void {
		var keys:Map<String, Bool> = [];
		for (index in 0...code.types.length)
			switch types.kind(index) {
				case Fun, Method:
					var signature = types.signature(index),
						shapes = [for (argument in signature.arguments) shapeCode(argument)];
					keys.set(shapeCode(signature.result) + shapes.join(""), true);
					if (shapes.length > 0)
						keys.set(shapeCode(signature.result) + shapes.slice(1).join(""), true);
				default:
			}
		var sorted = [for (key in keys.keys()) key];
		sorted.sort(Reflect.compare);
		for (key in sorted) {
			var shapes = [for (code in key.codePoints()) String.fromCharCode(code)],
				result = shapes[0],
				arguments = shapes.slice(1);
			var parameters = [for (argument in arguments) shapeType(argument)];
			var values = [
				for (index in 0...arguments.length)
					arguments[index] == "p" ? 'a[$index]' : (arguments[index] == "b" || arguments[index] == "c"
					|| arguments[index] == "s")
					? '(${shapeType(arguments[index])})*(int*)a[$index]' : '*(${shapeType(arguments[index])}*)a[$index]'
			];
			var call =
				'((${shapeType(result)} (*)(${parameters.length == 0 ? "void" : parameters.join(",")}))f)(${values.join(",")})';
			buffer.add('static void *hlc_call_$key( void *f, void **a, vdynamic *out ) {\n\t');
			buffer.add(switch result {
				case "v": '$call;\n\treturn NULL;\n';
				case "b", "c", "s", "i": 'out->v.i = (int)$call;\n\treturn &out->v.i;\n';
				case "l": 'out->v.i64 = $call;\n\treturn &out->v.i64;\n';
				case "f": 'out->v.f = $call;\n\treturn &out->v.f;\n';
				case "d": 'out->v.d = $call;\n\treturn &out->v.d;\n';
				default: 'return $call;\n';
			});
			buffer.add("}\n");
			var declared = ["void *w"].concat([for (index in 0...arguments.length) '${parameters[index]} p$index']);
			var packed = [for (index in 0...arguments.length) arguments[index] == "p" ? 'p$index' : '&p$index'];
			buffer.add('static ${shapeType(result)} hlc_wrap_$key( ${declared.join(", ")} ) {\n');
			buffer.add('\tvoid *args[] = {${packed.concat(["NULL"]).join(",")}};\n\tvdynamic ret;\n');
			buffer.add(switch result {
				case "v": '\thl_wrapper_call(w,args,&ret);\n';
				case "b", "c", "s", "i": '\thl_wrapper_call(w,args,&ret);\n\treturn (${shapeType(result)})ret.v.i;\n';
				case "l": '\thl_wrapper_call(w,args,&ret);\n\treturn ret.v.i64;\n';
				case "f": '\thl_wrapper_call(w,args,&ret);\n\treturn ret.v.f;\n';
				case "d": '\thl_wrapper_call(w,args,&ret);\n\treturn ret.v.d;\n';
				default: '\treturn hl_wrapper_call(w,args,&ret);\n';
			});
			buffer.add("}\n");
		}
		buffer.add("const hlc_signature hlc_signatures[] = {\n");
		for (key in sorted)
			buffer.add('\t{"$key",hlc_call_$key,(void*)hlc_wrap_$key},\n');
		buffer.add('\t{NULL,NULL,NULL}};\nconst int hlc_signature_count = ${sorted.length};\n\n');
	}

	/**
	 * The definitions of the pointers `names` gives for `indices` of a table, and the table the entry point fills them from:
	 * `hlc_KIND_refs` (each pointer's address) and `hlc_KIND_ref_indices`, in index order.
	 */
	function references(buffer:CText, type:String, kind:String, indices:Array<Int>, names:(Int) -> String):Void {
		indices.sort((a, b) -> a - b);
		for (index in indices)
			buffer.add('$type *${names(index)};\n');
		buffer.add('const int hlc_${kind}_ref_count = ${indices.length};\n');
		buffer.add('$type **const hlc_${kind}_refs[] = {');
		for (index in indices)
			buffer.add('&${names(index)},');
		buffer.add('NULL};\nconst int hlc_${kind}_ref_indices[] = {${indices.concat([-1]).join(",")}};\n\n');
	}

	/**
	 * `hlc_native_registrations`: the registration function (`hlp_NAME`, `DEFINE_PRIM`) of each native of the VM and the Haxeon
	 * runtime, by position in the native table, so the linker finds them and keeps no other; null for the natives of a library
	 * the runtime loads.
	 */
	function registrations(buffer:CText):Void {
		var names = [
			for (entry in code.natives)
				CModule.nativeSymbol(code.strings[entry.library], code.strings[entry.name]) == null
				? null : "hlp_" + code.strings[entry.name]
		];
		for (name in names)
			if (name != null)
				buffer.add('extern void *$name( const char **sign );\n');
		buffer.add("void *(*const hlc_native_registrations[])( const char **sign ) = {");
		for (name in names)
			buffer.add('\n\t${name ?? "NULL"},');
		buffer.add("\n\tNULL};\n\n");
	}

	/** The definition of `bytes` as the array `name`. */
	static function words(buffer:CText, name:String, bytes:haxe.io.Bytes):Void {
		// As little-endian 64-bit words, the byte order of every HashLink target: a C compiler reads an eighth of the numbers it
		// would read as bytes.
		buffer.add('const unsigned long long $name[] = {');
		var index = 0;
		while (index < bytes.length) {
			if (index % 128 == 0)
				buffer.add("\n");
			// The word's hexadecimal digits, most significant first, without leading zeros.
			buffer.add("0x");
			var started = false, nibble = 15;
			while (nibble >= 0) {
				var at = index + (nibble >> 1),
					value = at < bytes.length ? (bytes.get(at) >> ((nibble & 1) << 2)) & 15 : 0;
				if (started || value != 0 || nibble == 0) {
					buffer.addChar(value < 10 ? "0".code + value : "A".code + value - 10);
					started = true;
				}
				nibble--;
			}
			buffer.addChar(",".code);
			index += 8;
		}
		buffer.add("0};\n\n");
	}

	/**
	 * The functions' names, which stack traces show as the JIT's do: `hlc_qualified_names`, a zero after each, and where each slot's
	 * begins. They are not in the image, which the runtime decodes at every start.
	 */
	function qualifiedNames(buffer:CText):Void {
		var starts = [for (_ in 0...module.slotTypes.length) -1], names = new haxe.io.BytesBuffer();
		for (position in 0...code.functionNames.length) {
			starts[code.functions[position].functionIndex] = names.length;
			names.addString(code.functionNames[position]);
			names.addByte(0);
		}
		words(buffer, "hlc_qualified_names", names.getBytes());
		buffer.add('const int hlc_qualified_name_starts[] = {${starts.concat([-1]).join(",")}};\n\n');
	}

	/**
	 * The module image: this module with every function's body empty, which the runtime decodes into its types, globals,
	 * natives and constants (`hl_code_read`, `hl_module_init`) before the slots are pointed at the C functions; the slot table;
	 * and the layouts the C code assumes, which the runtime checks against its own before running anything. What the text
	 * names is `named`, so its declarations are written before it is.
	 */
	public function write(buffer:CText):Void {
		var stubbed = new HlCode();
		stubbed.ints = code.ints;
		stubbed.floats = code.floats;
		stubbed.strings = code.strings;
		stubbed.types = code.types;
		stubbed.globals = code.globals;
		stubbed.natives = code.natives;
		stubbed.constants = code.constants;
		stubbed.typeLifetimes = code.typeLifetimes;
		stubbed.entryPoint = code.entryPoint;
		stubbed.functions = [for (fn in code.functions) new HlFunction(fn.type, fn.functionIndex, [], [])];
		var bytes = HlWriter.encode(stubbed);
		// Room for all of the text, so that the largest file's buffer does not double. A byte of the image or of the names is up to
		// 19 characters in 8 of a word table; the names are written twice more, and the tables of types about double the image.
		var reserved = bytes.length;
		for (name in code.functionNames)
			reserved += name.byteLength();
		buffer.reserve(reserved * 5 + RESERVED_BYTES);
		buffer.add('const int hlc_image_size = ${bytes.length};\n');
		words(buffer, "hlc_image", bytes);
		qualifiedNames(buffer);
		buffer.add('const int hlc_slot_count = ${module.slotTypes.length};\n');
		buffer.add('const int hlc_entry = ${code.entryPoint};\n');
		buffer.add("void *hlc_functions[] = {");
		for (slot in 0...module.slotTypes.length) {
			buffer.add(slot % 4 == 0 ? "\n\t" : " ");
			if (module.slotTypes[slot] >= 0 && !module.native[slot])
				buffer.add("(void*)").add(module.functionPointer(slot, null)).add(",");
			else
				buffer.add("NULL,");
		}
		buffer.add("\n\tNULL};\n\n");
		// By C name, for the stack capture: a function the C compiler inlined is a frame when it is a generated one.
		var named =
			[for (slot in 0...module.slotTypes.length) if (module.slotTypes[slot] >= 0 && !module.native[slot]) slot];
		named.sort((a, b) -> Reflect.compare(module.cNames[a], module.cNames[b]));
		buffer.add('const int hlc_function_name_count = ${named.length};\n');
		buffer.add("const struct { const char *name; int slot; } hlc_function_names[] = {");
		for (slot in named)
			buffer.add('\n\t{"').add(module.cNames[slot]).add('",').int(slot).add("},");
		buffer.add("\n\t{NULL,-1}};\n\n");
		registrations(buffer);
		trampolines(buffer);
		// What the files name by stable names, each pointed at by the entry point before anything runs: the type descriptors, the
		// globals, the natives' pointers and the inline allocation descriptors.
		references(buffer, "hl_type", "type", [for (type in module.used.types.keys()) type],
			index -> module.typeNames[index]);
		references(buffer, "void", "global", [for (global in module.used.globals.keys()) global],
			index -> module.globalNames[index]);
		references(buffer, "void", "native", [for (slot in module.used.natives.keys()) slot], slot -> {
			var ptr = module.nativePointers[slot];
			if (ptr == null)
				throw new InternalError('Missing native pointer for slot $slot');
			ptr;
		});
		var allocations = [for (type in module.allocationTypes.keys()) type];
		allocations.sort((a, b) -> a - b);
		buffer.add('const int hlc_alloc_count = ${allocations.length};\n');
		buffer.add('const int hlc_alloc_types[] = {${allocations.concat([-1]).join(",")}};\n');
		for (type in allocations)
			buffer.add('hl_jit_alloc_data ${module.allocationNames[type]};\n');
		buffer.add("hl_jit_alloc_data *const hlc_alloc_refs[] = {");
		for (type in allocations)
			buffer.add('&${module.allocationNames[type]},');
		buffer.add("NULL};\n\n");
		// The C compiler's line table keeps a `#line` path relative to its working directory when the path is under it, so the
		// stack traces read the paths as written from here (`hlc_stack.c`).
		var paths = [for (pathId in module.sourcePaths.keys()) pathId.name()];
		paths.sort(Reflect.compare);
		buffer.add('const int hlc_source_path_count = ${paths.length};\n');
		buffer.add("const char *const hlc_source_paths[] = {");
		for (path in paths)
			buffer.add('\n\t${CModule.quote(path)},');
		buffer.add("\n\tNULL};\n\n");
		buffer.add('const int hlc_global_count = ${module.globalOffsets.length};\n');
		buffer.add('const int hlc_global_offsets[] = {${module.globalOffsets.concat([-1]).join(",")}};\n\n');
		buffer.add("/* Object layouts: type, field count, then field index and offset pairs; -1 ends the list. */\n");
		buffer.add("const int hlc_object_layouts[] = {\n");
		for (index in 0...code.types.length)
			if (types.isObject(index)) {
				var fields = [for (field in types.fields(index)) if (!types.isVoid(field.type)) field];
				buffer.add('\t$index,${fields.length},');
				for (field in fields)
					buffer.int(field.index)
						.add(",(int)offsetof(")
						.add(types.structName(index, null))
						.add(",f")
						.int(field.index)
						.add("),");
				buffer.add("\n");
			}
		buffer.add("\t-1};\n");
	}
}
