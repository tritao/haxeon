import compiler.Compiler.CompileResult;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.driver.LiveRefusal;
import std.encoding.Base64;
import std.fs.FileTree;

using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.DynamicJson;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * An Android module's baseline and the edits compiled against it (docs/design/ANDROID_BUILD.md): the build writes the identity
 * state (`--baseline-output`), and the host finds `main` by name; an edit compiled with `--baseline` patches or
 * reloads the module that state describes, building on the session when the session wrote it and loading it otherwise.
 */
class AndroidBaselineMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/android-baseline-test-" + SystemRandom.next(0x3fffffff);
		for (directory in [root, root + "/edit", root + "/cold"])
			HostFiles.createDirectory(directory);
		var main = root + "/Main.hx", module = root + "/app.hl", baseline = module + ".hcs";
		function arguments(output:String, ?from:String):Array<String> {
			var result = [
				"--target=hl",
				"--entry=Main",
				"--root=" + root,
				"--live",
				"--output=" + output,
				"--baseline-output=" + output + ".hcs",
				main
			];
			if (from != null)
				result.push("--baseline=" + from);
			return result;
		}
		function compile(output:String, ?from:String, session:CompilerSession, ?messages:Array<String>):CompileResult
			return CompilerDriver.compile(CompilerArguments.parse(arguments(output, from)), message -> {
				var target = messages;
				if (target != null)
					target.push(message);
			}, session);
		function description(output:String):Dynamic
			return DynamicJson.parse(HostFiles.readText(output + ".live.json"));

		HostFiles.writeText(main, "function main():Void trace(value());\nfunction value():Int return 1;\n");
		var session = new CompilerSession(), built = compile(module, null, session);
		expect(HostFiles.exists(baseline), "a build writes its baseline");

		// A body edit against the baseline the session wrote builds on the session and patches the module.
		HostFiles.writeText(main, "function main():Void trace(value());\nfunction value():Int return 2;\n");
		var edit = root + "/edit/app.hl", messages = [], warm = compile(edit, baseline, session, messages);
		expect(messages.indexOf("reusing compiler session") >= 0,
			"an edit against the baseline the session wrote reuses the session");
		expect(!warm.requiresReload && description(edit).patchAvailable == true && HostFiles.exists(edit + ".hlp"),
			"a body edit is a patch");
		expect(warm.baseRevision == built.revision, "the patch applies to the built revision");
		expect(HostFiles.exists(edit + ".hcs"), "an edit writes the baseline that follows it");

		// Another session loads the baseline and compiles the same edit to the same patch.
		var cold = root + "/cold/app.hl", coldMessages = [];
		compile(cold, baseline, new CompilerSession(), coldMessages);
		expect(coldMessages.indexOf("compiling against the baseline " + baseline) >= 0,
			"a session that did not write the baseline loads it");
		expect(HostFiles.readBytes(cold + ".hlp").compare(HostFiles.readBytes(edit + ".hlp")) == 0,
			"a loaded baseline patches as the session that wrote it does");

		// When the device rejects an edit and reports its running revision in `.live.refused`, the session retracts and stays warm.
		var identity = Base64.encode(HostFiles.readBytes(edit + ".hli").sub(4, 16));
		HostFiles.writeText(LiveRefusal.path(edit), new LiveRefusal(identity, built.revision, warm.revision).encode());
		HostFiles.writeText(main, "function main():Void trace(value());\nfunction value():Int return 3;\n");
		var warmRetried = [], warmAgain = compile(edit, baseline, session, warmRetried);
		expect(warmRetried.indexOf("reusing compiler session") >= 0,
			"a refused edit with the device revision retracts and reuses the warm session");
		expect(warmAgain.baseRevision == built.revision && !warmAgain.requiresReload,
			"a warm retry after refusal patches the revision the device runs");
		expect(!HostFiles.exists(LiveRefusal.path(edit)), "the refusal file is removed once taken back");

		// Without a refusal record, a baseline other than the one the session last wrote is loaded cold.
		HostFiles.writeText(main, "function main():Void trace(value());\nfunction value():Int return 4;\n");
		var retried = [], again = compile(edit, baseline, session, retried);
		expect(retried.indexOf("compiling against the baseline " + baseline) >= 0,
			"a baseline other than the one the session last wrote is loaded");
		expect(again.baseRevision == built.revision && !again.requiresReload,
			"an edit after a rejected one patches the revision the device runs");

		// Adding a module variable changes global layout and requires a reload.
		HostFiles.writeText(main,
			"var state:Int = 1;\nfunction main():Void trace(value() + state);\nfunction value():Int return 1;\n");
		var reload = compile(edit, baseline, session);
		expect(reload.requiresReload && description(edit).requiresReload == true, "a structural edit is a reload");

		var unlive = false;
		try
			CompilerArguments.parse(["--target=hl", "--entry=Main", "--baseline=" + baseline, main])
		catch (_:Dynamic)
			unlive = true;
		expect(unlive, "a baseline requires a live compile");
		FileTree.removeAll(root).unwrap();
		println("Android baseline tests passed");
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;
}
