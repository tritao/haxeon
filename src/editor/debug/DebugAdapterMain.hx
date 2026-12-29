package editor.debug;

import std.process.Environment;


/** The debug adapter's entry point: `haxeon debug-adapter`, the Debug Adapter Protocol over standard input and output. */
class DebugAdapterMain {
	static function main():Void
		Environment.exit(run(Environment.arguments()));

	/** Serves one debugging session until the client disconnects; `--haxeon=PATH` is the command that builds the projects it launches. */
	public static function run(arguments:Array<String>):Int {
		var haxeon = "haxeon";
		for (argument in arguments)
			if (argument.startsWith("--haxeon="))
				haxeon = argument.removePrefix("--haxeon=");
			else
				throw new compiler.core.UsageError('Unexpected debug-adapter argument "$argument"');
		new DebugAdapter(haxeon).serve();
		return 0;
	}
}
