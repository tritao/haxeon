import compiler.core.DynamicJson;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;

/**
 * A live session that starts after another one published the module (the compile server started after the editor
 * restarts) patches that module: it resumes the history recorded beside it, so the first edit keeps the module identity
 * and continues its revisions instead of assembling a new module the running app must reload. A module whose recorded
 * history does not match it, or whose history another build of the compiler recorded, starts a new module.
 */
class LiveRestartMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/live-restart-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx", output = root + "/live.hl";
		function build(session:CompilerSession, value:Int):Dynamic {
			HostFiles.writeText(main,
				"class Main {\n"
				+ "  @:keep public static function start(arguments:String):Void {}\n"
				+ "  @:keep public static function tick():Int return "
				+ value
				+ ";\n"
				+ "  @:keep public static function scale():Float return 0.25 * "
				+ value
				+ ";\n"
				+ "  @:keep public static function close():Int return 0;\n"
				+ (value < 4 ? "  @:keep public static function extra(by:Int):Int return by * " + value + ";\n" : "")
				+ "  @:keep public static function saveState():String return \"\";\n"
				+ "  @:keep public static function restoreState(state:String):Void {}\n"
				+ "  public static function main():Void {}\n"
				+ "}\n");
			CompilerDriver.compile(CompilerArguments.parse([
				"--target=hl",
				"--entry=Main",
				"--root=" + root,
				"--live",
				"--output=" + output,
				main
			]), _ -> {}, session);
			return DynamicJson.parse(HostFiles.readText(output + ".live.json"));
		}
		var original = new CompilerSession(), first = build(original, 1);
		// The same edit made in a session that kept its history, which the restarted session must match.
		var warm = build(original, 2);
		var reverted = build(original, 1);
		first = build(original, 1);
		expect(first.revision == reverted.revision, "a build that changes nothing must keep the published revision");
		// The compile server records the history once it is idle, and a new one resumes it.
		expect(original.recordLiveState(), "an idle session must record the published module's history");
		var restarted = new CompilerSession();
		// A live run warms its new worker with the unchanged program; that must not make the running app reload.
		var warmup = build(restarted, 1);
		expect(warmup.moduleIdentity == first.moduleIdentity,
			"a restarted session must keep the published module's identity");
		expect(warmup.requiresReload == false && (warmup.revision == first.revision || warmup.patchAvailable == true),
			"warming a restarted session must not force a reload");
		var edit = build(restarted, 2);
		expect(edit.moduleIdentity == first.moduleIdentity,
			"a restarted session must keep the published module's identity");
		expect(edit.revision == warmup.revision + 1, "a restarted session must continue the published revisions");
		expect(edit.patchAvailable == true && edit.requiresReload == false,
			"the first edit after a restart must patch, not reload");
		expect(ValueText.of(edit.changedFunctions) == ValueText.of(warm.changedFunctions),
			"the first edit after a restart must patch what a warm session patches: "
			+ ValueText.of(edit.changedFunctions)
			+ " against "
			+ ValueText.of(warm.changedFunctions));
		var next = build(restarted, 3);
		expect(next.moduleIdentity == first.moduleIdentity && next.patchAvailable == true
			&& next.requiresReload == false,
			"edits after the first must keep patching");
		expect(restarted.recordLiveState(), "the resumed session must record its own publications");
		// History a resumed session recorded (its constant pools included) resumes again.
		var resumed = new CompilerSession(), again = build(resumed, 4);
		expect(again.moduleIdentity == first.moduleIdentity
			&& again.revision == next.revision + 1
			&& again.patchAvailable == true
			&& again.requiresReload == false,
			"history recorded by a resumed session must resume again");
		expect(resumed.recordLiveState(), "the resumed session must record its own publications");
		// That edit dropped `extra`, whose slot the history keeps without its code (`HlFunctionCache.vacate`): a session resuming
		// it lowers the slot from what is left, and patches.
		var vacated = build(new CompilerSession(), 5);
		expect(vacated.moduleIdentity == first.moduleIdentity
			&& vacated.revision == again.revision + 1
			&& vacated.patchAvailable == true
			&& vacated.requiresReload == false,
			"history that keeps a dropped function's slot must resume and patch");
		next = vacated;
		// Another build of the compiler, at the same path (a compile server rebuilt in place), lowers the unchanged functions
		// its history holds differently, so it starts a new module.
		var rebuilt = build(new CompilerSession("another build of the compiler"), 4);
		expect(rebuilt.moduleIdentity != first.moduleIdentity,
			"history recorded by another build of the compiler must not be resumed");
		// A module the history does not describe (here, one whose marker names another revision) starts a new module.
		HostFiles.writeText(output + ".live.full", next.moduleIdentity + ":" + ValueText.of(next.revision + 7));
		var stale = build(new CompilerSession(), 6);
		expect(stale.moduleIdentity != first.moduleIdentity, "history recorded for another module must not be resumed");
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a restarted live session patches the module the previous session published");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
