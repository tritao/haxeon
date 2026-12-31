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
 * Under `--strict-live` the host refuses any edit that cannot patch. Two common edits patch: a parameter added to a
 * constructor, and a lambda inserted before its siblings at the same anchor, which renumbers them. Callbacks registered
 * before the edit keep running their own functions.
 */
class LiveStrictSignatureLambdaMain {
	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_LIVE_STRICT"]);
		var root = HostFiles.fullPath(".") + "/out/live-strict-signature-lambda-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx",
			output = root + "/live.hl",
			host = root + "/live-host.hl";
		function write(edited:Bool):Void
			HostFiles.writeText(
				main,
				"class Item {\n"
					+ "  public var v:Int;\n"
					+ (edited ? "  public function new(v:Int, w:Int) this.v = v + w;\n"
					: "  public function new(v:Int) this.v = v;\n")
					+ "}\n"
					+ "class Main {\n"
					+ "  static var ticks = 0;\n"
					+ "  static var handlers:Array<Int->Int> = [];\n"
					+ "  static function register():Void {\n"
					+ (edited ? "    handlers.push(x -> x - 4);\n" : "")
					+ "    handlers.push(x -> x + 1);\n"
					+ "    handlers.push(x -> x * 10);\n"
					+ "  }\n" // The edited value is 3 only when the stored handlers still return 2 and 10 and the new constructor ran.
					+ (edited
					? "  static function value():Int return handlers[0](1) * 100 + handlers[1](1) == 210 && new Item(1, 2).v == 3 ? 3 : 2;\n"
					: "  static function value():Int return new Item(1).v;\n")
					+ "  @:keep public static function start(arguments:String):Void register();\n" // A host that never applies the edit stops after about 30 s, so the test fails instead of hanging.
					+ "  @:keep public static function tick():Int { std.time.Clock.sleep(0.01); return value() == 3 || ++ticks > 3000 ? 0 : 1; }\n"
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
		write(false);
		build(output, "Main", root, [main], true);
		build(host, "cli.live.LiveHost", "src", ["src/cli/live/LiveHost.hx"], false);
		var hl = HostFiles.fullPath(Environment.variable("HAXEON_SDK") + "/bin/hl"
			+ (HostSystem.systemName() == "Windows" ? ".exe" : ""));
		Environment.setVariable("HAXEON_LIVE_STRICT", "1");
		var process = ProcessStatus.start(hl, [host, output, "Main", "[]"]);
		Clock.sleep(1.5);
		write(true);
		build(output, "Main", root, [main], true);
		var captured = process.capture();
		var log = captured.stdout.toString();
		Console.writeError(captured.stderr.toString());
		var status = ProcessStatus.wait(process);
		process.close();
		Console.write(log);
		expect(!log.contains("LIVE PATCH REFUSED"),
			"the strict host must not refuse a constructor parameter or a renumbered lambda");
		expect(log.contains("patched live module to revision 2"), "the host must patch the edit");
		expect(!log.contains("reloading"), "strict mode must not reload the module");
		expect(status == 0,
			'stored handlers must keep their functions and the new constructor must run; the host exited with $status');
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a strict live host patches a constructor parameter and a lambda inserted before its siblings");
		restore();
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
