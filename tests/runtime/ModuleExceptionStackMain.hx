using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;

/**
 * An exception a loaded module throws reaches the host with the module's frames named in its message, under the module's own
 * message: the host's stack starts at its call into the module, so without them a failure in a live app names no line of it.
 * An exception the module kept and threw again later (as an app loop does with a failure it stops on) names where it was
 * made, not where it was thrown again.
 */
class ModuleExceptionStackMain {
	static function main():Void {
		var direct = failure("Deep.inner() + 1");
		expectFrames(direct, ["Deep.inner(Main.hx:2)", "main(Main.hx:7)"], "thrown where it was made");
		var kept = failure("{ Loop.step(); Loop.finish(); }");
		expectFrames(kept, ["Deep.inner(Main.hx:2)", "Loop.step(Main.hx:4)"], "kept and thrown again");
		if (indexOf(kept.split("\n"), "Loop.finish") >= 0)
			throw 'the message names where a kept exception was thrown again, not where it was made: $kept';
		Sys.println("PASS: a module's exception names the module's frames where it was made");
	}

	/** The message of what the module whose `main` returns `body` throws to the host. */
	static function failure(body:String):String {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx",
			"class Holder { public static var items:Dynamic = null; public static var kept:Null<haxe.Exception> = null; }\n"
			+ "class Deep { public static function inner():Int return Holder.items.length; }\n"
			+ "class Loop {\n"
			+ "  public static function step():Void try Deep.inner() catch (error:haxe.Exception) Holder.kept = error;\n"
			+ "  public static function finish():Int { var kept = Holder.kept; if (kept != null) throw kept; return 0; }\n"
			+ "}\n"
			+ 'function main():Int return $body;\n');
		var build = compiler.compile("Main"),
			live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().flatten(),
				build.artifact.hashLink().runtimeIdentity).unwrap();
		var message:Null<String> = null;
		try {
			live.callInt(live.requireFunctionId("main"));
		} catch (error:haxe.Exception) {
			message = error.message;
		}
		live.dispose();
		if (message == null)
			throw 'the module\'s Null access did not reach the host ($body)';
		return message;
	}

	static function expectFrames(message:String, frames:Array<String>, what:String):Void {
		var lines = message.split("\n");
		if (lines[0] != "Null access")
			throw '$what: the message does not start with the module\'s own: $message';
		var last = -1;
		for (frame in frames) {
			var at = indexOf(lines, frame);
			if (at <= last)
				throw '$what: the message does not name $frame after the frames before it: $message';
			last = at;
		}
		if (indexOf(lines, "LoadedModule") >= 0)
			throw '$what: the message repeats the host\'s frames: $message';
	}

	static function indexOf(lines:Array<String>, part:String):Int {
		for (i in 0...lines.length)
			if (lines[i].indexOf(part) >= 0)
				return i;
		return -1;
	}
}
