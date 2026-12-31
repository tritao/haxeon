import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

/** A running live host applies an edit published after it started, from the small patch summary, without reloading. */
class LiveHostPatchMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/live-host-patch-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx",
			output = root + "/live.hl",
			host = root + "/live-host.hl";
		function write(value:Int):Void
			HostFiles.writeText(
				main,
				"class Main {\n"
					+ "  static var ticks = 0;\n"
					+ "  static function value():Int return "
					+ value
					+ ";\n"
					+ "  @:keep public static function start(arguments:String):Void {}\n" // A host that never applies the edit stops after about 30 s, so the test fails instead of hanging.
					+ "  @:keep public static function tick():Int { std.time.Clock.sleep(0.01); return value() == 2 || ++ticks > 3000 ? 0 : 1; }\n"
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
		write(1);
		build(output, "Main", root, [main], true);
		build(host, "cli.live.LiveHost", "src", ["src/cli/live/LiveHost.hx"], false);
		var hl = HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin/hl"
			+ (HostSystem.systemName() == "Windows" ? ".exe" : ""));
		var process = ProcessStatus.start(hl, [host, output, "Main", "[]"]);
		Clock.sleep(1.5);
		write(2);
		build(output, "Main", root, [main], true);
		var summarized = HostFiles.exists(output + ".live.patch.json");
		var captured = process.capture();
		var log = captured.stdout.toString();
		Console.writeError(captured.stderr.toString());
		var status = ProcessStatus.wait(process);
		process.close();
		Console.write(log);
		expect(summarized, "the edit must publish a patch summary for the host to read");
		expect(status == 0, 'the host must exit cleanly after applying the edit; it exited with $status');
		expect(log.contains("patched live module"), "the host must patch the edit in place");
		expect(!log.contains("reloading"), "the edit must not reload the module");
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a running live host patches an edit from the summary");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
