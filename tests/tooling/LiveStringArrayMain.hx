import compiler.core.DynamicJson;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Under the live host, the host and the loaded app each declare String, and arrays the runtime creates natively
 * (String.split) carry whichever String was registered first. App code must treat them as its own Array<String>:
 * viewing them, and concatenating them with arrays the app built, as a cold run of the same program does.
 */
class LiveStringArrayMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/live-string-array-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx";
		HostFiles.writeText(main,
			"class Main {\n"
			+ "  static var status = 1;\n"
			+ "  @:keep public static function start(arguments:String):Void {\n"
			+ "    var parts:Array<String> = \"a,b\".split(\",\");\n"
			+ "    var joined = parts.concat([\"c\"]).concat(\"d,e\".split(\",\"));\n"
			+ "    var back = [\"z\"].concat(parts);\n"
			+ "    status = joined.join(\"\") == \"abcde\" && back.join(\"\") == \"zab\" ? 0 : 2;\n"
			+ "  }\n"
			+ "  @:keep public static function tick():Int return 0;\n"
			+ "  @:keep public static function close():Int return status;\n"
			+ "  @:keep public static function saveState():String return \"\";\n"
			+ "  @:keep public static function restoreState(state:String):Void {}\n"
			+ "  public static function main():Void {}\n"
			+ "}\n");
		var output = root + "/live.hl", host = root + "/live-host.hl";
		CompilerDriver.compile(CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--live",
			"--output=" + output,
			main
		]), _ -> {}, new CompilerSession());
		var description:Dynamic = DynamicJson.parse(HostFiles.readText(output + ".live.json"));
		expect(HostFiles.readText(output + ".live.stamp") == description.moduleIdentity + ":" + description.revision,
			"a live build must stamp its publication key for the host to poll");
		CompilerDriver.compile(CompilerArguments.parse([
			"--target=hl",
			"--entry=cli.live.LiveHost",
			"--compat=haxe",
			"--root=src",
			"--output=" + host,
			"src/cli/live/LiveHost.hx"
		]), _ -> {}, new CompilerSession());
		expect(HostFiles.exists(host), "the live host must build");
		var status = ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [host, output, "Main", "[]"]);
		expect(status == 0,
			'string arrays from the host and the app must concatenate under the live host; it exited with $status');

		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: host-created string arrays concatenate with app string arrays under the live host");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
