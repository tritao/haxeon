import compiler.core.DynamicJson;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import driver.NamedMains;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

/**
 * `--strict-live` refuses an edit that cannot patch, and the app keeps the revision it runs. The refused revision must not
 * break the session: the next build patches the running revision, refused edits included. A build that needs a fresh layout
 * keeps numbering the module's revisions instead of starting over. A build from a new compiler session, which has none of
 * the running module's history, is refused too instead of reloading.
 */
class LiveStrictRefusalMain {
	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_LIVE_STRICT"]);
		var root = HostFiles.fullPath(".") + "/out/live-strict-refusal-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx",
			output = root + "/live.hl",
			host = root + "/live-host.hl",
			stop = root + "/stop";
		function write(value:Int, extraGlobal:Bool):Void
			HostFiles.writeText(
				main,
				"class Main {\n"
					+ "  static var ticks = 0;\n"
					+ (extraGlobal ? "  static var counted:Int = 0;\n" : "")
					+ "  static function value():Int return " + value + ";\n"
					+ "  @:keep public static function start(arguments:String):Void {}\n" // The app stops once it runs revision 3 and the test is done; a host that never applies the edit stops after about
					// 30 s, so the test fails instead of hanging.
					+ "  @:keep public static function tick():Int { std.time.Clock.sleep(0.01); "
					+ (extraGlobal ? "counted++; " : "")
					+ "return value() == 3 && std.fs.Files.metadata(\"" + stop.replace("\\",
					"/") + "\").isOk() || ++ticks > 3000 ? 0 : 1; }\n"
					+ "  @:keep public static function close():Int return 0;\n"
					+ "  @:keep public static function saveState():String return \"\";\n"
					+ "  @:keep public static function restoreState(state:String):Void {}\n"
					+ "  public static function main():Void {}\n"
					+ "}\n"
			);
		var session = new CompilerSession();
		// The one plain build is the live host, which is the compiler's own source and builds with Haxe compatibility.
		function build(path:String, entry:String, rootDirectory:String, sources:Array<String>, live:Bool):Void
			CompilerDriver.compile(CompilerArguments.parse([
				"--target=hl",
				"--entry=" + entry,
				"--root=" + rootDirectory,
				"--output="
					+ path
			].concat(live ? ["--live"] : []).concat(sources)),
				_ -> {}, live ? session : new CompilerSession());
		function revision():Int {
			var description:Dynamic = DynamicJson.parse(HostFiles.readText(output + ".live.json"));
			return description.revision;
		}
		write(1, false);
		build(output, "Main", root, [main], true);
		build(host, "cli.live.LiveHost", "src", ["src/cli/live/LiveHost.hx"], false);
		var hl = HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin/hl"
			+ (HostSystem.systemName() == "Windows" ? ".exe" : ""));
		Environment.setVariable("HAXEON_LIVE_STRICT", "1");
		var process = ProcessStatus.start(hl, [host, output, "Main", "[]"]);
		Clock.sleep(1.5);
		// A new static variable is a global the running module cannot take, so the build reloads and strict mode refuses it.
		write(2, true);
		build(output, "Main", root, [main], true);
		var refusedRevision = revision();
		var waited = 0;
		while (!HostFiles.exists(output + ".live.refused") && waited++ < 2000)
			Clock.sleep(0.01);
		expect(HostFiles.exists(output + ".live.refused"), "the strict host must record the refusal for the compiler");
		var record = HostFiles.readText(output + ".live.refused");
		// Undoing the global and editing again patches the revision the host still runs.
		write(3, false);
		build(output, "Main", root, [main], true);
		var patchedRevision = revision();
		var summary:Dynamic = DynamicJson.parse(HostFiles.readText(output + ".live.patch.json"));
		var consumed = !HostFiles.exists(output + ".live.refused");
		Clock.sleep(1.5);
		// A new compiler session (a crashed worker's replacement, say) has a module identity of its own and cannot patch.
		write(4, false);
		if (HostFiles.exists(output + ".live.state"))
			HostFiles.deleteFile(output + ".live.state");
		CompilerDriver.compile(CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--output=" + output,
			"--live",
			main
		]), _ -> {},
			new CompilerSession());
		Clock.sleep(1.5);
		HostFiles.writeText(stop, "");
		var captured = process.capture();
		var log = captured.stdout.toString();
		Console.writeError(captured.stderr.toString());
		var status = ProcessStatus.wait(process);
		process.close();
		Console.write(log);
		expect(refusedRevision == 2,
			'a build that needs a fresh layout must keep numbering revisions; it was revision $refusedRevision');
		expect(record.endsWith(":1:2"),
			'the refusal record must name the running and the refused revision: $record');
		expect(consumed, "the compiler must consume the refusal record");
		expect(patchedRevision == 3,
			'the build after the refusal must take a new revision; it was revision $patchedRevision');
		expect(summary.baseRevision == 1,
			'the build after the refusal must patch the running revision 1, not ${summary.baseRevision}');
		expect(log.split("LIVE PATCH REFUSED").length == 3,
			"the host must refuse the edit that cannot patch and the new session's build, and nothing else");
		expect(log.contains("the compiler no longer has the history of the running module"),
			"the host must say why it refuses the new session's build");
		expect(!HostFiles.exists(output + ".live.refused"),
			"a build the compiler cannot fix must not leave a refusal record");
		expect(log.contains("patched live module to revision 3"), "the host must patch the edit after the refusal");
		expect(!log.contains("reloading"), "strict mode must not reload the module");
		expect(status == 0, 'the host must exit cleanly after applying the edit; it exited with $status');
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a strict live host refuses an edit, patches the next one against the revision it runs, and refuses a new compiler session's build");
		restore();
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
