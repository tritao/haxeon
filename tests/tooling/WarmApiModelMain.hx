import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.Console;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * An API description made in a session that kept its last analysis (a compile server's) is the one a fresh session makes. An
 * unannotated inline constant whose value is another constant gets its type from that one, and a check that types no body reading
 * it never asked for the type: describing the standard library a second time failed on `std.build.InputFiles.FLAG`.
 */
class WarmApiModelMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/warm-api-model-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var source = root + "/Source.hx", reader = root + "/Reader.hx", other = root + "/Other.hx";
		function describe(session:Null<CompilerSession>, name:String):String {
			var output = root + "/" + name + ".json";
			CompilerDriver.check(CompilerArguments.parse([
				"--target=hl",
				"--no-output",
				"--root=" + root,
				"--api-source=" + root,
				"--api-json=" + output,
				source,
				reader,
				other
			]), _ -> {}, session);
			return HostFiles.readText(output);
		}
		var session = new CompilerSession();
		function expectFresh(what:String):String {
			var warm = describe(session, "warm");
			expect(warm == describe(new CompilerSession(), "fresh"),
				'$what: the kept session describes it as a fresh one does');
			return warm;
		}
		HostFiles.writeText(source, 'class Source { public static inline final FLAG = "--flag="; }');
		// No field but inline ones, and one with another field: a kept class of either kind gives its types.
		HostFiles.writeText(reader,
			"class Reader { public static inline final FLAG = Source.FLAG; public static function read():Bool return FLAG == Source.FLAG; }");
		HostFiles.writeText(other,
			"class Other { public static inline final FLAG = Reader.FLAG; public static final made = [FLAG]; public static function count():Int return 1; }");
		var first = expectFresh("the first analysis");
		expect(expectFresh("nothing changed") == first,
			"describing the same sources again must give the same description");
		HostFiles.writeText(other,
			"class Other { public static inline final FLAG = Reader.FLAG; public static final made = [FLAG]; public static function count():Int return 2; }");
		expectFresh("a body edited");
		HostFiles.writeText(source, "class Source { public static inline final FLAG = 7; }");
		expect(expectFresh("the constant's type changed") != first, "the constants must take the new type");
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a kept session describes inline constants as a fresh one does");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition) {
			Console.writeError("FAIL: " + message + "\n");
			Environment.exit(1);
		}
	}
}
