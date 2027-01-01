import compiler.Compiler;
import compiler.compilation.BackendArtifacts;
import runtime.NumberText;
import std.code.LoadedModule;
import std.code.Patch;
import std.process.Environment;
import std.time.Clock;

class ProfilerHotReloadTarget {
	static function main():Void {
		var args = Environment.arguments(),
			beforePatch = args.length > 0 ? NumberText.parseFloat(args[0]) : 5.0,
			afterPatch = args.length > 1 ? NumberText.parseFloat(args[1]) : 3.0;
		var compiler = new Compiler("stdlib");
		// The patch below needs the revisions only a live-patching build counts.
		compiler.livePatching = true;
		compiler.update("Work.hx",
			"function work():Int { var result = 42; if (true) { var scoped = result + 100; result = scoped - 99; scoped = scoped + 0; } result = result - 1; try { throw \"profile\"; } catch (error:Int) { result = 0; } catch (error:Exception) { result = result + 0; } return result; }");
		compiler.update("Main.hx", "function main():Int return Work.work();");
		var initial = compiler.compile("Main"),
			loaded =
				LoadedModule.load(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(initial.artifact)).toBytes(),
				BackendArtifacts.hashLink(initial.artifact).runtimeIdentity).unwrap(),
			workId = loaded.requireFunctionId("Work.work");
		Clock.sleep(2.0);
		runFor(loaded, workId, beforePatch);
		compiler.update("Work.hx",
			"function work():Int { var result = 43; if (true) { var scoped = result + 100; result = scoped - 99; scoped = scoped + 0; } result = result - 1; try { throw \"profile\"; } catch (error:Int) { result = 0; } catch (error:Exception) { result = result + 0; } return result; }");
		var changed = compiler.compile("Main");
		loaded.apply(new Patch(initial.revision, changed.revision,
			BackendArtifacts.hashLink(changed.artifact).patchBytes,
			changed.changedFunctions)).unwrap();
		println("PATCHED");
		runFor(loaded, workId, afterPatch);
		loaded.dispose();
	}

	static function runFor(loaded:std.code.LoadedModule, workId:Int, seconds:Float):Void {
		var until = Clock.unixTime() + seconds, value = 0;
		while (Clock.unixTime() < until)
			value ^= loaded.callInt(workId);
		if (value == -1)
			println(value);
	}
}
