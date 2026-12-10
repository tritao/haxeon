import compiler.tools.CompilerArguments;
import compiler.tools.CompilerDriver;
import compiler.tools.CompilerSession;
import sys.FileSystem;
import sys.io.File;

/**
 * A one-shot build with a query store keeps its result (`BuildResults`, ADR 0025 F3 d): the same build in a later process is
 * answered from it, with the warnings the build gave and the files it wrote left as they are, and is built again when one of
 * its output files, a source or the output it writes to is another. The store keeps the last build's result only.
 */
class StoredBuildResultMain {
	static final MAIN = "class Main { public static function main():Int { var counts = new Map<String, Int>(); "
		+ "var missing:Int = counts.get(\"none\"); return Lib.value() + missing; } }";

	static function main():Void {
		var root = FileSystem.fullPath(".") + "/out/stored-build-result-" + Std.random(0x3fffffff);
		FileSystem.createDirectory(root);
		File.saveContent(root + "/Main.hx", MAIN);
		File.saveContent(root + "/Lib.hx", "class Lib { public static function value():Int return 1; }");

		var cold = build(root, "main.hl");
		expect(!cold.answered, "the first build is built");
		expect(cold.warnings != "", "the first build warns");
		var built = File.getBytes(root + "/main.hl");

		var again = build(root, "main.hl");
		expect(again.answered, "the same build in a new session is answered by the store");
		expect(again.warnings == cold.warnings, "the stored result warns as the build did:\n" + again.warnings);
		expect(File.getBytes(root + "/main.hl").compare(built) == 0, "the stored result leaves the output as it was");

		// The store keeps the last build's result: one to another output takes its place.
		expect(!build(root, "other.hl").answered, "a build to another output is built");
		expect(!build(root, "main.hl").answered, "the build of the first output is built again after another output's");
		expect(build(root, "main.hl").answered, "the build after it is answered");

		File.saveContent(root + "/main.hl.functions", "edited");
		expect(!build(root, "main.hl").answered, "a build whose output was edited is built");
		expect(build(root, "main.hl").answered, "the build after it is answered");

		File.saveContent(root + "/Lib.hx", "class Lib { public static function value():Int return 2; }");
		var edited = build(root, "main.hl");
		expect(!edited.answered, "a build whose source was edited is built");
		expect(Sys.command(Sys.getEnv("HAXEON_SDK") + "/bin/hl", [root + "/main.hl"]) == 2, "the edited build runs");
		expect(build(root, "main.hl").answered, "the build after the edit is answered");
		expect(!build(root, "main.hl", ["--session=fresh"]).answered,
			"a fresh-session build is not answered from the store");
		Sys.println("PASS: a query store answers an unchanged one-shot build, and builds again once an input or output changed");
	}

	/** One build in a session of its own, as a process of its own runs it, with the store in `root`. */
	static function build(root:String, output:String, ?extra:Array<String>):{answered:Bool, warnings:String} {
		var args = [
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--root=stdlib",
			"--verbosity=normal",
			"--query-store=" + root + "/store",
			"--output=" + root + "/" + output
		];
		if (extra != null)
			for (arg in extra)
				args.push(arg);
		args.push(root + "/Main.hx");
		args.push(root + "/Lib.hx");
		var request = CompilerArguments.parse(args);
		var lines:Array<String> = [], warnings = new StringBuf(), session = new CompilerSession();
		CompilerDriver.compileOnce(request, line -> lines.push(line), session, text -> warnings.add(text));
		session.saveOneShotQueryStore(request);
		return {
			answered: [for (line in lines) if (StringTools.endsWith(line, "(stored result)")) line].length > 0,
			warnings: warnings.toString()
		};
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw "StoredBuildResultMain: " + message;
}
