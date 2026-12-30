package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module is no program with a build of its own"
#end
import std.fs.Files;
import std.fs.Path;
import std.regex.Regex;

@:hlNative("haxeon_runtime", "__sys_program_build_id")
internal extern function nativeBuildId():Null<String>;

/**
 * The build id of the program that runs, apart from `Environment` so that a program reads files for it only when it asks.
 */
class ProgramIdentity {
	/**
	 * The build id linked into the program that runs: the digest of the C sources a program compiled ahead of time was built
	 * from. It is part of the executable, so it is that program's wherever the file is copied, and costs no file read. Null for
	 * a module the VM runs.
	 */
	public static function linked():Null<String>
		return nativeBuildId();

	/**
	 * The program's build id: a digest that is the same for two runs exactly when they run the same build, so what a program
	 * made can be kept under it and reused until it is rebuilt differently. It is the one `linked` into the program, else the
	 * one the build wrote beside `Environment.programPath()` (as `.build-id`); null for a module without either (one not built
	 * by haxeon, or moved without its file).
	 */
	public static function current():Null<String> {
		var built = linked();
		if (built != null)
			return built;
		var identity = switch Files.readText(Path.of(Environment.programPath().toString() + ".build-id")) {
			case Ok(text): text.trim();
			case Err(_): return null;
		};
		// A digest is 64 lowercase hex digits; anything else is not an id the build wrote.
		return Regex.compile("^[0-9a-f]{64}$").unwrap().isMatch(identity) ? identity : null;
	}
}
