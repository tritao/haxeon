package compiler.backend.c;

import compiler.backend.hl.HlCode;
import compiler.core.InternalError;

/**
 * `image.c` of a C build (docs/design/AOT_BACKEND.md): the module's `hl_code`, the runtime's types, globals, natives and
 * constants as tables of numbers (`CStaticCode`), the slot table, the generated functions by C name, the call trampolines, the
 * code that sets the pointers the files name, and the layouts the runtime checks. It is written last, from the tables of
 * `module` once every function is written, and is the one file that depends on table positions.
 *
 * Its initialized data holds hardly any pointer: the executable is position independent, so each one would be a relocation
 * the loader applies at every start. A pointer only the linker knows, to a function or a variable, is set by code instead.
 */
class CImage {
	/** Room for what a small program's image file holds beside its tables. */
	static inline final RESERVED_BYTES = 65536;

	/** The most assignments one C function of `assignments` has, which keeps the C compiler's time on it small. */
	static inline final ASSIGNMENTS = 500;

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
		std.Comparison.sort(sorted);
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
		buffer.add('hlc_signature hlc_signatures[${sorted.length + 1}];\n');
		buffer.add('const int hlc_signature_count = ${sorted.length};\n');
		assignments(buffer, "hlc_fill_signatures", "void", "", sorted.length, index -> {
			var key = sorted[index];
			buffer.add("hlc_signatures[").int(index).add('].key = "').add(key).add('";\n\thlc_signatures[')
				.int(index).add("].call = hlc_call_").add(key).add(";\n\thlc_signatures[")
				.int(index).add("].wrap = (void*)hlc_wrap_").add(key).add(";");
		});
	}

	/**
	 * The function `name`, which makes `count` assignments, each written by `assign`, in functions of at most `ASSIGNMENTS`.
	 * The addresses it stores are computed by its code, so none is a relocation. The parts are compiled without optimisation
	 * (`HLC_ONCE`): each runs once, and gcc takes a time quadratic in such a run of stores to find none of them dead. An
	 * optimising gcc would also store neighbouring function addresses from a vector register it loads from the GOT, whose
	 * entries the linker could then not do without.
	 */
	static function assignments(buffer:CText, name:String, parameters:String, arguments:String, count:Int,
			assign:(Int) -> Void):Void {
		var parts = Math.trunc((count + ASSIGNMENTS - 1) / ASSIGNMENTS);
		for (part in 0...parts) {
			buffer.add("HLC_ONCE static void ").add(name).add("_").int(part).add("( ").add(parameters).add(" ) {");
			var end = (part + 1) * ASSIGNMENTS;
			for (index in part * ASSIGNMENTS...(end < count ? end : count)) {
				buffer.add("\n\t");
				assign(index);
			}
			buffer.add("\n}\n");
		}
		buffer.add("void ").add(name).add("( ").add(parameters).add(" ) {");
		for (part in 0...parts)
			buffer.add("\n\t").add(name).add("_").int(part).add("(").add(arguments).add(");");
		buffer.add("\n}\n\n");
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
				buffer.add("extern void *").add(name).add("( const char **sign );\n");
		buffer.add("void *(*const hlc_native_registrations[])( const char **sign ) = {");
		for (name in names)
			buffer.add("\n\t").add(name ?? "NULL").add(",");
		buffer.add("\n\tNULL};\n\n");
	}

	/** The definition of `bytes` as the array `name`. */
	public static function words(buffer:CText, name:String, bytes:std.bytes.Bytes):Void {
		// As little-endian 64-bit words, the byte order of every HashLink target: a C compiler reads an eighth of the numbers it
		// would read as bytes.
		var length = bytes.length;
		buffer.reserve(name.byteLength() + 48 + length * 3);
		buffer.add("const unsigned long long ").add(name).add("[] = {");
		var index = 0;
		while (index < length) {
			if ((index & 127) == 0)
				buffer.addChar("\n".code);
			// The word's hexadecimal digits, most significant first, without leading zeros.
			buffer.add("0x");
			var started = false, nibble = 15;
			while (nibble >= 0) {
				var at = index + (nibble >> 1);
				var value = at < length ? (bytes.get(at) >> ((nibble & 1) << 2)) & 15 : 0;
				if (started || value != 0 || nibble == 0) {
					buffer.addChar(value < 10 ? 48 + value : 55 + value);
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
	 * `hlc_function_names`, by C name, for the stack capture: a function the C compiler inlined is a frame when it is a generated
	 * one. Each entry is where the name starts in `hlc_c_names` and the function's slot.
	 */
	function functionNames(buffer:CText, slots:Array<Int>):Void {
		slots.sort((a, b) -> std.Comparison.compare(module.cNames[a], module.cNames[b]));
		var names = new std.bytes.BytesBuffer(), entries = new CText();
		for (slot in slots) {
			entries.add("\n\t{").int(names.length).add(",").int(slot).add("},");
			names.addString(module.cNames[slot]);
			names.addByte(0);
		}
		words(buffer, "hlc_c_names", names.getBytes());
		buffer.add('const int hlc_function_name_count = ${slots.length};\n');
		buffer.add("const struct { int name; int slot; } hlc_function_names[] = {");
		buffer.addText(entries);
		buffer.add("\n\t{-1,-1}};\n\n");
	}

	/**
	 * The functions' names, which stack traces show as the JIT's do: `hlc_qualified_names`, a zero after each, and where each slot's
	 * begins. The `hl_code` does not hold them.
	 */
	function qualifiedNames(buffer:CText):Void {
		var starts = [for (_ in 0...module.slotTypes.length) -1], names = new std.bytes.BytesBuffer();
		for (position in 0...code.functionNames.length) {
			starts[code.functions[position].functionIndex] = names.length;
			names.addString(code.functionNames[position]);
			names.addByte(0);
		}
		words(buffer, "hlc_qualified_names", names.getBytes());
		buffer.add('const int hlc_qualified_name_starts[] = {${starts.concat([-1]).join(",")}};\n\n');
	}

	/**
	 * The module's `hl_code` as tables (`CStaticCode`); the slot table; and the layouts the C code assumes, which the runtime
	 * checks against its own when asked to. What the text names is `named`, so its declarations are written before it is.
	 */
	public function write(buffer:CText, inlineTable:Null<std.bytes.Bytes>):Void {
		// Room for most of the text, so that the largest file's buffer does not double as often.
		var reserved = 0;
		for (name in code.functionNames)
			reserved += name.byteLength();
		for (value in code.strings)
			reserved += value.byteLength();
		buffer.reserve(reserved * 5 + code.types.length * 200 + RESERVED_BYTES);
		buffer.add("#include <hlmodule.h>\n\n");
		buffer.add('#if defined(__clang__)\n#define HLC_ONCE __attribute__((optnone))\n'
			+ '#elif defined(__GNUC__)\n#define HLC_ONCE __attribute__((optimize("O0")))\n'
			+ '#else\n#define HLC_ONCE\n#endif\n\n');
		new CStaticCode(module).write(buffer);
		qualifiedNames(buffer);
		if (inlineTable != null) {
			// In a section of its own, which the debugger scripts read from an executable without symbols (`CInlineTable`).
			buffer.add('#if defined(__APPLE__)\n__attribute__((section("__TEXT,__hlc_inline"), used))\n'
				+ '#elif defined(__ELF__)\n__attribute__((section("hlc_inline"), used))\n#endif\n');
			words(buffer, "hlc_inline_table", CInlineTable.section(inlineTable));
		}
		buffer.add("const int hlc_slot_count = ").int(module.slotTypes.length).add(";\n");
		buffer.add("const int hlc_entry = ").int(code.entryPoint).add(";\n");
		// Zero until the entry point has them filled, as each would be a relocation.
		var generated =
			[for (slot in 0...module.slotTypes.length) if (module.slotTypes[slot] >= 0 && !module.native[slot]) slot];
		buffer.add("void *hlc_functions[").int(module.slotTypes.length + 1).add("];\n");
		assignments(buffer, "hlc_fill_functions", "void", "", generated.length, index -> {
			var slot = generated[index];
			buffer.add("hlc_functions[").int(slot).add("] = (void*)").add(module.functionPointer(slot, null)).add(";");
		});
		functionNames(buffer, generated.copy());
		registrations(buffer);
		trampolines(buffer);
		// What the files name by stable names: the type descriptors, and, pointed at by the entry point before anything runs, the
		// globals, the natives' pointers and the inline allocation descriptors.
		var usedTypes = [for (type in module.used.types.keys()) type];
		usedTypes.sort((a, b) -> a - b);
		for (type in usedTypes)
			buffer.add("hl_type *").add(module.typeNames[type]).add(";\n");
		assignments(buffer, "hlc_fill_types", "void", "", usedTypes.length, index -> {
			var type = usedTypes[index];
			buffer.add(module.typeNames[type]).add(" = hlc_type_table + ").int(type).add(";");
		});
		var usedGlobals = [for (global in module.used.globals.keys()) global];
		usedGlobals.sort((a, b) -> a - b);
		for (global in usedGlobals)
			buffer.add("void *").add(module.globalNames[global]).add(";\n");
		assignments(buffer, "hlc_fill_globals", "unsigned char *data, const int *at", "data,at", usedGlobals.length,
			index -> {
				var global = usedGlobals[index];
				buffer.add(module.globalNames[global]).add(" = data + at[").int(global).add("];");
			});
		var usedNatives = [for (slot in module.used.natives.keys()) slot];
		usedNatives.sort((a, b) -> a - b);
		var nativeNames = [for (slot in usedNatives) {
			var pointer = module.nativePointers[slot];
			if (pointer == null)
				throw new InternalError('Missing native pointer for slot $slot');
			pointer;
		}];
		for (name in nativeNames)
			buffer.add("void *").add(name).add(";\n");
		assignments(buffer, "hlc_fill_natives", "void **functions", "functions", usedNatives.length,
			index -> buffer.add(nativeNames[index]).add(" = functions[").int(usedNatives[index]).add("];"));
		var allocations = [for (type in module.allocationTypes.keys()) type];
		allocations.sort((a, b) -> a - b);
		buffer.add("const int hlc_alloc_count = ").int(allocations.length).add(";\n");
		buffer.add("const int hlc_alloc_types[] = {");
		for (type in allocations)
			buffer.int(type).addChar(",".code);
		buffer.add("-1};\n");
		for (type in allocations)
			buffer.add("hl_jit_alloc_data ").add(module.allocationNames[type]).add(";\n");
		buffer.add("hl_jit_alloc_data *const hlc_alloc_refs[] = {");
		for (type in allocations)
			buffer.add("&").add(module.allocationNames[type]).addChar(",".code);
		buffer.add("NULL};\n\n");
		// The C compiler's line table keeps a `#line` path relative to its working directory when the path is under it, so the
		// stack traces read the paths as written from here (`hlc_stack.c`).
		var paths = [for (pathId in module.sourcePaths.keys()) pathId.name()];
		std.Comparison.sort(paths);
		buffer.add("const int hlc_source_path_count = ").int(paths.length).add(";\n");
		buffer.add("const char *const hlc_source_paths[] = {");
		for (path in paths)
			buffer.add("\n\t").add(CModule.quote(path)).addChar(",".code);
		buffer.add("\n\tNULL};\n\n");
		buffer.add("const int hlc_global_count = ").int(module.globalOffsets.length).add(";\n");
		buffer.add("const int hlc_global_offsets[] = {");
		for (offset in module.globalOffsets)
			buffer.int(offset).addChar(",".code);
		buffer.add("-1};\n\n");
		buffer.add("/* Object layouts: type, field count, then field index and offset pairs; -1 ends the list. */\n");
		buffer.add("const int hlc_object_layouts[] = {\n");
		for (index in 0...code.types.length)
			if (types.isObject(index)) {
				var allFields = types.fields(index);
				var nonVoidCount = 0;
				for (field in allFields)
					if (!types.isVoid(field.type))
						nonVoidCount++;
				buffer.add("\t").int(index).addChar(",".code).int(nonVoidCount).addChar(",".code);
				if (nonVoidCount > 0) {
					var structName = types.structName(index, null);
					for (field in allFields)
						if (!types.isVoid(field.type))
							buffer.int(field.index)
								.add(",(int)offsetof(")
								.add(structName)
								.addChar(",".code)
								.add(field.cName)
								.add("),");
				}
				buffer.addChar("\n".code);
			}
		buffer.add("\t-1};\n");
	}
}
