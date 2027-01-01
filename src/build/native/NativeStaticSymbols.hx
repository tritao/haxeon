package build.native;

import compiler.core.InternalError;
import platform.HostFiles;
import std.bytes.Bytes;
import std.regex.Regex;
import std.text.StringBuilder;
import std.thread.Once;

/**
 * Generates C symbol-registration glue for static libraries linked into an AOT executable (`--target=hlc`).
 *
 * Reads GNU `ar` / MSVC `lib` archive symbol indices (`!<arch>\n/ ` or `/SYM64/`) directly from bytes, and falls
 * back to `nm -g` on macOS Mach-O archives.
 */
class NativeStaticSymbols {
	/** Compiled by the first that asks: most commands read no archive. */
	static final PATTERNS = new Once<{
		identifier:Regex,
		cxxMangled:Regex,
		nmTextSymbol:Regex,
		nonIdentifier:Regex
	}>();

	static function patterns()
		return PATTERNS.get(() -> {
			identifier: Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap(),
			cxxMangled: Regex.compile("^_+Z").unwrap(),
			nmTextSymbol: Regex.compile("^[0-9a-fA-F]+\\s+T\\s+_?([A-Za-z_][A-Za-z0-9_]*)$").unwrap(),
			nonIdentifier: Regex.compile("[^A-Za-z0-9_]").unwrap()
		});

	/** Lists globally defined C-style symbols in `archivePath`. */
	public static function readArchiveSymbols(archivePath:String, isMacOs:Bool, ?nmExecutable:String):Array<String> {
		if (!HostFiles.exists(archivePath))
			throw new InternalError('Static archive does not exist: $archivePath');
		if (isMacOs)
			return readArchiveSymbolsWithNm(archivePath, nmExecutable ?? "nm");
		return parseArchiveIndex(HostFiles.readBytes(archivePath), archivePath);
	}

	/** Parses an ELF/COFF GNU `ar` or MSVC `lib` archive symbol index (`/` or `/SYM64/`). */
	public static function parseArchiveIndex(bytes:Bytes, label:String = "<archive>"):Array<String> {
		if (bytes.length < 68 || bytes.getString(0, 8) != "!<arch>\n")
			throw new InternalError('$label is not a valid ar archive');
		var memberName = bytes.getString(8, 16),
			is64 = memberName.startsWith("/SYM64/"),
			is32 = !is64 && memberName.startsWith("/ ");
		if (!is32 && !is64)
			throw new InternalError('$label has no symbol index as its first archive member');
		var sizeText = bytes.getString(56, 10).trim(),
			memberSize:Null<Int> = switch Int.parse(sizeText) {
				case Ok(value): value;
				case Err(_): null;
			};
		if (memberSize == null || memberSize < 0)
			throw new InternalError('$label has an invalid symbol index size "$sizeText"');
		var end = 68 + memberSize;
		if (end > bytes.length)
			end = bytes.length;
		var entrySize = is64 ? 8 : 4;
		if (68 + entrySize > end)
			return [];
		var symbolCount = is64 ? readUInt64BeAsInt(bytes, 68) : readUInt32Be(bytes, 68);
		var namesStart = 68 + entrySize + symbolCount * entrySize;
		if (namesStart >= end)
			return [];
		var names:Array<String> = [],
			pos = namesStart;
		while (pos < end) {
			var nul = pos;
			while (nul < end && bytes.get(nul) != 0)
				nul++;
			if (nul > pos) {
				var name = bytes.getString(pos, nul - pos);
				if (patterns().identifier.isMatch(name) && !patterns().cxxMangled.isMatch(name))
					names.push(name);
			}
			pos = nul + 1;
		}
		return names;
	}

	static function readArchiveSymbolsWithNm(archivePath:String, nmExecutable:String):Array<String> {
		var output = HostCommand.text(nmExecutable, ["-g", archivePath]);
		if (output == null)
			throw new InternalError('Cannot list symbols of $archivePath with $nmExecutable');
		var names:Array<String> = [];
		for (line in output.split("\n")) {
			var trimmed = line.trim();
			var matched = patterns().nmTextSymbol.find(trimmed);
			if (matched != null) {
				var name = matched.group(1);
				if (name != null && !patterns().cxxMangled.isMatch(name))
					names.push(name);
			}
		}
		return names;
	}

	/**
	 * Filters `archiveSymbols` to those referenced by `nativesTxt` (unless `open` is listed, which retains all symbols)
	 * plus any symbols matching `pattern`, then deduplicates and sorts in `strcmp` order.
	 */
	public static function filterSymbols(archiveSymbols:Array<String>, libraryName:String, nativesTxt:Null<String>,
			?pattern:String):Array<String> {
		var keepAll = false,
			used = new Map<String, Bool>();
		if (nativesTxt == null) {
			keepAll = true;
		} else {
			var prefix = 'c $libraryName ';
			used.set("haxeon_cxx_thunk_last_error", true);
			for (line in nativesTxt.split("\n")) {
				var trimmed = line.trim();
				if (trimmed == "open") {
					keepAll = true;
					break;
				}
				if (trimmed.startsWith(prefix))
					used.set(trimmed.removePrefix(prefix), true);
			}
		}
		var regex = pattern != null && pattern != "" ? Regex.compile(pattern).unwrap() : null,
			seen = new Map<String, Bool>(),
			result:Array<String> = [];
		for (name in archiveSymbols) {
			if (seen.exists(name) || patterns().cxxMangled.isMatch(name))
				continue;
			if (keepAll || used.exists(name) || (regex != null && regex.isMatch(name))) {
				seen.set(name, true);
				result.push(name);
			}
		}
		std.Comparison.sort(result);
		return result;
	}

	/** Renders `<library>-symbols.c` registering `symbols` under `libraryName`. */
	public static function renderLibrarySymbolsC(libraryName:String, symbols:Array<String>):String {
		var register = registerFunctionName(libraryName),
			out = new StringBuilder();
		out.append('/* The functions of $libraryName, linked into this program (NativeStaticSymbols). */\n');
		out.append("/* As native/runtime/static_library.h declares them. */\n");
		out.append("typedef struct { const char *name; void *address; } haxeon_native_static_symbol;\n");
		out.append("typedef struct haxeon_native_static_library {\n");
		out.append("\tconst char *name;\n");
		out.append("\tconst haxeon_native_static_symbol *symbols;\n");
		out.append("\tint count;\n");
		out.append("\tstruct haxeon_native_static_library *next;\n");
		out.append("} haxeon_native_static_library;\n");
		out.append("extern void haxeon_native_register_static( haxeon_native_static_library *library );\n\n");
		for (name in symbols)
			out.append('extern void $name( void );\n');
		out.append("\nstatic const haxeon_native_static_symbol symbols[] = {\n");
		for (name in symbols)
			out.append('\t{ "$name", (void *)$name },\n');
		out.append("\t{ 0, 0 }\n};\n");
		out.append('static haxeon_native_static_library library = { "$libraryName", symbols, ${symbols.length}, 0 };\n\n');
		out.append('void $register( void ) {\n');
		out.append("\thaxeon_native_register_static(&library);\n");
		out.append("}\n");
		return out.toString();
	}

	/** Renders `static_libraries.c` defining `hlc_register_static_libraries(void)`. */
	public static function renderRegistryC(libraryNames:Array<String>):String {
		var out = new StringBuilder();
		out.append("/* The native libraries linked into this program (NativeStaticSymbols). */\n");
		for (lib in libraryNames)
			out.append('void ${registerFunctionName(lib)}( void );\n');
		out.append("\nvoid hlc_register_static_libraries( void ) {\n");
		for (lib in libraryNames)
			out.append('\t${registerFunctionName(lib)}();\n');
		out.append("}\n");
		return out.toString();
	}

	/** C identifier for a library's registration function, matching CMake's `string(MAKE_C_IDENTIFIER)`. */
	public static function registerFunctionName(libraryName:String):String
		return "haxeon_register_static_" + patterns().nonIdentifier.replace(libraryName, "_");

	static function readUInt32Be(bytes:Bytes, offset:Int):Int
		return (bytes.get(offset) << 24) | (bytes.get(offset + 1) << 16) | (bytes.get(offset + 2) << 8)
			| bytes.get(offset + 3);

	static function readUInt64BeAsInt(bytes:Bytes, offset:Int):Int
		return readUInt32Be(bytes, offset + 4);
}
