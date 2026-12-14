using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;

/**
 * An exception a loaded module throws reaches the host with the module's frames named in its message, under the module's own
 * message: the host's stack starts at its call into the module, so without them a failure in a live app names no line of it.
 */
class ModuleExceptionStackMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx",
			"class Holder { public static var items:Dynamic = null; }\n"
			+ "class Deep { public static function inner():Int return Holder.items.length; }\n"
			+ "function main():Int return Deep.inner() + 1;\n");
		var build = compiler.compile("Main"),
			live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().flatten(),
				build.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("main");
		var message:Null<String> = null;
		try {
			live.callInt(mainId);
		} catch (error:haxe.Exception) {
			message = error.message;
		}
		live.dispose();
		if (message == null)
			throw "the module's Null access did not reach the host";
		var lines = message.split("\n");
		if (lines[0] != "Null access")
			throw 'the message does not start with the module\'s own: $message';
		var inner = indexOf(lines, "Deep.inner(Main.hx:2)"), caller = indexOf(lines, "main(Main.hx:3)");
		if (inner < 0 || caller < 0 || inner > caller)
			throw 'the message does not name the module\'s frames, innermost first: $message';
		if (indexOf(lines, "LoadedModule") >= 0)
			throw 'the message repeats the host\'s frames: $message';
		Sys.println("PASS: a module's exception names the module's frames");
	}

	static function indexOf(lines:Array<String>, part:String):Int {
		for (i in 0...lines.length)
			if (lines[i].indexOf(part) >= 0)
				return i;
		return -1;
	}
}
