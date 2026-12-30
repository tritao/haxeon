import compiler.core.Paths;
#if !wasm
import std.process.Environment;
#end

/**
 * The checkout's HashLink VM, in the bin of Haxeon's SDK, for a test that runs a program it compiled. The test driver and the
 * suite runner export HAXEON_SDK and put the runtime on the library path.
 */
class TestHashLink {
	public static function vm():String
		return Paths.join([directory(), "hl"]);

	/** The VM's directory, the SDK's bin. */
	public static function directory():String {
		#if wasm
		var sdk:Null<String> = null;
		#else
		var sdk = Environment.variable("HAXEON_SDK");
		#end
		if (sdk == null || sdk == "")
			throw Exception("HAXEON_SDK is not set: run the test through the test driver (scripts/haxeon dev test)");
		return Paths.join([sdk, "bin"]);
	}
}
