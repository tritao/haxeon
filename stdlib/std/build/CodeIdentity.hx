package std.build;

import std.bytes.Bytes;
import std.crypto.Sha256;
import std.fs.Files;
import std.fs.Path;
#if !wasm
import std.process.Environment;
#end

#if !wasm
/** The files of the loaded libraries on Windows and Apple systems; empty elsewhere. */
@:hlNative("haxeon_runtime", "__sys_loaded_libraries")
internal extern function nativeLoadedLibraries():Array<String>;
#end

/**
 * Which code and native libraries a running program was built from, for caches whose entries are only valid for the code that
 * computed them.
 */
class CodeIdentity {
	/**
	 * A fingerprint of the module named `name` (its qualified module name, for example "machinekit.hobbing.HobMesh"): its own
	 * source, the source of everything it imports directly or indirectly, the compiler and the compile defines. Editing the
	 * module or anything it depends on changes it; editing any other module does not. Null for a module that is not part of
	 * the program.
	 */
	public static function ofModule(name:String):Null<String>
		return CodeIdentityTable.lookup(name);

	/**
	 * The files of the shared libraries this process has loaded whose names start with `namePrefix`, as the loader maps them
	 * (wherever they were found, each once, sorted). Call it after the first call into the library, which is what loads it.
	 * Lists on Linux, Windows and macOS; empty elsewhere. A library that is not a file, as macOS's system libraries in the
	 * shared cache are not, is left out.
	 */
	public static function mappedLibraries(namePrefix:String):Array<String> {
		#if wasm
		return [];
		#else
		var seen = Map<String, Bool>();
		var paths:Array<String> = [];
		for (path in loadedFiles()) {
			if (!Path.of(path).name().startsWith(namePrefix) || seen.exists(path))
				continue;
			if (Files.metadata(path) is Err(_))
				continue;
			seen.set(path, true);
			paths.push(path);
		}
		std.Comparison.sort(paths);
		return paths;
		#end
	}

	#if !wasm
	/** Every file the loader has mapped, possibly more than once. */
	static function loadedFiles():Array<String> {
		if (Environment.operatingSystem() != Linux)
			return nativeLoadedLibraries();
		var maps = switch Files.readText("/proc/self/maps") {
			case Ok(text): text;
			case Err(_): return [];
		};
		var paths:Array<String> = [];
		for (line in maps.split("\n")) {
			var slash = line.find("/");
			if (slash != null)
				paths.push(line.slice(slash));
		}
		return paths;
	}
	#end

	/**
	 * A fingerprint of the content of the shared libraries this process has loaded whose file names start with `namePrefix`
	 * (their names and SHA-256 digests, not their locations), so a program run from a temporary directory with its libraries found
	 * through the library path is identified the same as one run beside them. Null where none can be listed.
	 */
	public static function loadedLibrariesContent(namePrefix:String):Null<String> {
		var paths = mappedLibraries(namePrefix);
		if (paths.length == 0)
			return null;
		var entries = [for (path in paths) Path.of(path).name() + ":" + fileDigest(path)];
		std.Comparison.sort(entries);
		return Sha256.digest(Bytes.ofString(entries.join("\n"))).toHex();
	}

	/** The SHA-256 digest of the file `path`'s bytes, in lowercase hexadecimal. */
	public static function fileDigest(path:String):String
		return Sha256.digest(Files.read(path).unwrap()).toHex();
}
