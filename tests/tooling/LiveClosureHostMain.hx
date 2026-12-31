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
 * A live host given a patch that deletes a lambda the app stored: the runtime refuses it, because the closure would be
 * stranded. A strict host shows the refusal with what holds the closure and keeps running; the default host reloads. An app
 * that rebuilds what holds its handlers (`liveRelease`, `liveRebuild`) takes the same edit as a patch. A hook that throws is
 * the app's error: the host reports it as a warning, and the patch's outcome is what the runtime did.
 */
class LiveClosureHostMain {
	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_LIVE_STRICT"]);
		var strict = run(true, "");
		expect(strict.contains("LIVE PATCH REFUSED"),
			"the strict host must refuse the patch that strands a stored closure");
		expect(strict.contains("1 stored closure still references it (held by Main.handlers[0])"),
			"the strict host must say what holds the stranded closure");
		expect(!strict.contains("reloading"), "the strict host must not reload");
		var lenient = run(false, "");
		expect(lenient.contains("patch rejected; reloading module")
			&& lenient.contains("held by Main.handlers[0]"),
			"the default host must reload, saying why");
		var rebuilt = run(true, "rebuild");
		expect(rebuilt.contains("patched live module to revision 2") && !rebuilt.contains("LIVE PATCH REFUSED"),
			"a strict host must patch the edit when the app rebuilds what held the closure");
		// A `liveRebuild` that throws after the patch applied: revision 2 runs, the host says so, and the next edit patches it.
		var rebuildThrew = run(true, "throwingRebuild");
		expect(rebuildThrew.contains("patched live module to revision 2")
			&& rebuildThrew.contains("patched live module to revision 3"),
			"a strict host must keep patching when the app's liveRebuild throws");
		expect(rebuildThrew.contains("haxeon: warning: Main.liveRebuild() threw: rebuild failed"),
			"the host must report the throwing liveRebuild with its exception message");
		expect(!rebuildThrew.contains("LIVE PATCH REFUSED"), "a throwing liveRebuild must not refuse the patch");
		// A `liveRelease` that throws after letting go: the patch applies, and `liveRebuild` still runs.
		var releaseThrew = run(true, "throwingRelease");
		expect(releaseThrew.contains("patched live module to revision 2")
			&& releaseThrew.contains("patched live module to revision 3"),
			"a strict host must patch when the app's liveRelease throws");
		expect(releaseThrew.contains("haxeon: warning: Main.liveRelease() threw: release failed"),
			"the host must report the throwing liveRelease with its exception message");
		expect(releaseThrew.contains("app: rebuilt 1 handler"),
			"the host must run liveRebuild after a throwing liveRelease");
		expect(!releaseThrew.contains("LIVE PATCH REFUSED"), "a throwing liveRelease must not refuse the patch");
		println("PASS: a live host refuses or reloads a patch that strands a stored closure, and patches it when the app rebuilds its handlers");
		restore();
	}

	/**
	 * Runs a host on a program that stores two handlers, deletes the first, and returns what the host printed. `hooks` is the
	 * app's: none (""), rebuilding ones ("rebuild"), or rebuilding ones of which `liveRebuild` or `liveRelease` throws
	 * ("throwingRebuild", "throwingRelease"); with throwing ones a third edit follows, which the host must patch too.
	 */
	static function run(strict:Bool, hooks:String):String {
		var root = HostFiles.fullPath(".") + "/out/live-closure-host-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx",
			output = root + "/live.hl",
			host = root + "/live-host.hl",
			stop = (root + "/stop").replace("\\", "/");
		function write(handlers:Array<String>):Void
			HostFiles.writeText(
				main,
				"class Main {\n"
					+ "  static var ticks = 0;\n"
					+ "  static var handlers:Array<Int->Int> = [];\n"
					+ "  static function register():Void {\n"
					+ [for (handler in handlers) '    handlers.push($handler);\n'].join("")
					+ "  }\n"
					+ "  @:keep public static function start(arguments:String):Void register();\n"
					+ (hooks == "" ? "" : "  @:keep public static function liveRelease():Void {\n    handlers = [];\n"
					+ (hooks == "throwingRelease" ? "    throw \"release failed\";\n" : "") + "  }\n"
					+ "  @:keep public static function liveRebuild():Void {\n    register();\n"
					+ "    println(\"app: rebuilt \" + handlers.length + \" handler\");\n"
					+ (hooks == "throwingRebuild" ? "    throw \"rebuild failed\";\n" : "")
					+ "  }\n") // About 30 s at most, so a host that never applies the edit fails the test instead of hanging it.
					+ "  @:keep public static function tick():Int { std.time.Clock.sleep(0.01); return std.fs.Files.metadata(\""
					+ stop
					+ "\").isOk() || ++ticks > 3000 ? 0 : 1; }\n"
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
		write(["x -> x + 1", "x -> x * 10"]);
		build(output, "Main", root, [main], true);
		build(host, "cli.live.LiveHost", "src", ["src/cli/live/LiveHost.hx"], false);
		var hl = HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin/hl"
			+ (HostSystem.systemName() == "Windows" ? ".exe" : ""));
		Environment.setVariable("HAXEON_LIVE_STRICT", strict ? "1" : "0");
		var process = ProcessStatus.start(hl, [host, output, "Main", "[]"]);
		Clock.sleep(1.5);
		write(["x -> x * 10"]);
		build(output, "Main", root, [main], true);
		Clock.sleep(2.5);
		if (hooks.startsWith("throwing")) {
			write(["x -> x * 20"]);
			build(output, "Main", root, [main], true);
			Clock.sleep(2.5);
		}
		HostFiles.writeText(stop, "");
		var captured = process.capture();
		var log = captured.stdout.toString();
		Console.writeError(captured.stderr.toString());
		ProcessStatus.wait(process);
		process.close();
		Console.write(log);
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		return log;
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
