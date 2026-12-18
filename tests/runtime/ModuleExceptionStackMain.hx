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
		expectFrames(direct, ["Deep.inner(Main.hx:", "main(Main.hx:"], "thrown where it was made");
		var kept = failure("{ Loop.step(); Loop.finish(); }");
		expectFrames(kept, ["Deep.inner(Main.hx:", "Loop.step(Main.hx:"], "kept and thrown again");
		if (indexOf(kept.split("\n"), "Loop.finish") >= 0)
			throw 'the message names where a kept exception was thrown again, not where it was made: $kept';
		// The listener's frame comes first (Deep.field is inlined into it), then the pump that called it: the frames where the
		// failure happened, not those of the rethrows after it.
		var pumped = failure("Pump.run()");
		expectFrames(pumped, ["Pump.run:run#dispatch", "Pump.dispatch(Main.hx:", "Pump.run(Main.hx:"],
			"a listener's failure a pump and a loop throw again");
		Sys.println("PASS: a module's exception names the module's frames where it was made");
	}

	/** The message of what the module whose `main` returns `body` throws to the host. */
	static function failure(body:String):String {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx",
			"class Holder { public static var items:Dynamic = null; public static var kept:Null<haxe.Exception> = null; public static var point:Point = cast null; }\n"
			+ "class Point { public var x = 1; public function new() {} }\n"
			+ "class Pump {\n"
			+ "  public static function dispatch(listeners:Array<() -> Void>):Void { var failure:Dynamic = null; for (listener in listeners) try listener() catch (error:Dynamic) if (failure == null) failure = error; if (failure != null) throw failure; }\n"
			+ "  public static function run():Int { var kept:Null<haxe.Exception> = null; try dispatch([() -> { Deep.field(); }]) catch (error:haxe.Exception) kept = error; if (kept != null) throw kept; return 0; }\n"
			+ "}\n"
			+ "class Deep { public static function inner():Int return Holder.items.length; public static function field():Int return Holder.point.x; }\n"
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
			live.callInt(live.requireFunctionId("Main.main"));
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
		if (lines.length < 2)
			throw '$what: the message names no frames: $message';
		if (lines[1].indexOf(".new(") >= 0 || lines[1].indexOf("RuntimeError.raise") >= 0)
			throw '$what: the message starts with the frames that made the exception: $message';
		var last = -1;
		for (frame in frames) {
			var at = indexOf(lines, frame);
			if (at <= last)
				throw '$what: the message does not name $frame after the frames before it: $message';
			last = at;
		}
		if (indexOf(lines, "LoadedModule") >= 0 || indexOf(lines, "ModuleExceptionStackMain.") >= 0)
			throw '$what: the message repeats the host\'s frames: $message';
	}

	static function indexOf(lines:Array<String>, part:String):Int {
		for (i in 0...lines.length)
			if (lines[i].indexOf(part) >= 0)
				return i;
		return -1;
	}
}
