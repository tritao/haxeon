package std.process;

#if wasm
#error "std.process is not available on Wasm: a Wasm module is no program with a build of its own"
#end
import std.fs.Files;
import std.fs.Path;

/**
 * The build id of the program that runs, apart from `Environment` so that a program reads files for it only when it asks.
 */
class ProgramIdentity {
	/**
	 * A digest the build wrote beside `Environment.programPath()` (as `.build-id`), the same for two runs exactly when they run
	 * the same build, so what a program made can be kept under it and reused until it is rebuilt differently. Null when the
	 * build wrote none (a program not built by haxeon, or one moved without it).
	 */
	public static function current():Null<String> {
		var identity = switch Files.readText(Path.of(Environment.programPath().toString() + ".build-id")) {
			case Ok(text): StringTools.trim(text);
			case Err(_): return null;
		};
		// A digest is 64 lowercase hex digits; anything else is not an id the build wrote.
		return ~/^[0-9a-f]{64}$/.match(identity) ? identity : null;
	}
}
