package build;

import compiler.core.Paths;
import platform.HostSystem;
import platform.Target;
import project.Sdk;

/** The VM's directory: the bin of Haxeon's SDK (docs/design/SDK_LAYOUT.md). */
class HashLinkPath {
	public static function directory(home:String):String
		return Paths.join([home, "bin"]);

	/**
	 * The SDK's static libraries for this machine (`lib/<target>`, the target as `Target` spells it, which the native build's
	 * `haxeon-sdk` names them by): the VM's archive and the profiler's function hooks.
	 */
	public static function libraryDirectory(home:String):String
		return Paths.join([home, "lib", Target.detectHost().toString()]);

	public static function executable(home:String, name:String = "hl"):String
		return Paths.join([directory(home), name + (HostSystem.isWindows() ? ".exe" : "")]);

	/**
	 * The VM's command line before the bytecode of a program that holds the compiler. Its functions are many and most of its
	 * processes short, or mark concurrently, so it gains nothing by young collections, and compiling the card marks they need
	 * into every store takes a small build about 15% longer (docs/design/GENERATIONAL_NURSERY_GC.md). An option of the VM and
	 * not of the environment, which the programs a command runs would inherit.
	 */
	public static function compilerVm(home:String):Array<String>
		return [executable(home), "--gc-full-only"];

	/**
	 * The directories the VM loads native libraries from by name: the VM's own and, in a checkout, `out/`, where the native build
	 * leaves the libraries tests load.
	 */
	public static function libraryPath(home:String):Array<String> {
		var source = Sdk.source(home);
		return source == null ? [directory(home)] : [Paths.join([source, "out"]), directory(home)];
	}
}
