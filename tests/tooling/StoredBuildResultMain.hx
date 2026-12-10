import build.execution.CompilerClient;
import compiler.tools.CompilerArguments;
import compiler.tools.CompilerDriver;
import compiler.tools.CompilerSession;
import haxe.io.Path;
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
		testLayeredBaseStore(root);
		testWithQueryStoreAutoDetection(root);
		Sys.println("PASS: a query store answers an unchanged one-shot build, and builds again once an input or output changed");
	}

	/**
	 * A new project seeded from a read-only `--query-store-base` (ADR 0025 / ADR 0005) restores unchanged shared/stdlib
	 * modules from the base store, writes byte-identical output to a cold build, and saves a self-contained project store.
	 */
	static function testLayeredBaseStore(root:String):Void {
		var appRoot = root + "/app";
		FileSystem.createDirectory(appRoot);
		File.saveContent(appRoot + "/App.hx",
			"class App { public static function main():Int { var m = new Map<String, Int>(); m.set(\"k\", Lib.value()); return (m.get(\"k\") ?? 0) + 1; } }");
		function runApp(output:String, extra:Array<String>):Array<String> {
			var args = [
				"--target=hl",
				"--entry=App",
				"--root=" + appRoot,
				"--root=" + root,
				"--root=stdlib",
				"--verbosity=diagnostic",
				"--output=" + appRoot + "/" + output
			];
			for (arg in extra)
				args.push(arg);
			args.push(appRoot + "/App.hx");
			args.push(root + "/Lib.hx");
			var request = CompilerArguments.parse(args), lines:Array<String> = [], session = new CompilerSession();
			CompilerDriver.compileOnce(request, line -> lines.push(line), session, _ -> {});
			session.saveOneShotQueryStore(request);
			return lines;
		}
		runApp("cold.hl", ["--query-store=off"]);
		var coldBytes = File.getBytes(appRoot + "/cold.hl");
		var layeredLines = runApp("layered.hl", [
			"--query-store-base=" + root + "/store",
			"--query-store=" + appRoot + "/app-store"
		]);
		var joined = layeredLines.join("\n");
		expect(joined.indexOf("stored modules restored:") >= 0 && joined.indexOf("stored modules restored: 0 of") < 0,
			"layered build restores shared/stdlib modules from --query-store-base:\n" + joined);
		expect(File.getBytes(appRoot + "/layered.hl").compare(coldBytes) == 0,
			"layered build output is byte-identical to a cold build");
		expect(Sys.command(Sys.getEnv("HAXEON_SDK") + "/bin/hl", [appRoot + "/layered.hl"]) == 3,
			"layered build runs with expected exit code");
		var selfContained = runApp("layered.hl", ["--query-store=" + appRoot + "/app-store"]);
		expect([for (line in selfContained) if (StringTools.endsWith(line, "(stored result)")) line].length > 0,
			"project store written after seeding from --query-store-base is self-contained");
	}

	/**
	 * `CompilerClient.withQueryStore` resolves the read-only base store with precedence:
	 * explicit `--query-store-base=` > `HAXEON_QUERY_STORE_BASE` env var > `<home>/queries` when that directory exists.
	 */
	static function testWithQueryStoreAutoDetection(root:String):Void {
		var buildRoot = Path.join([root, "client-build"]),
			sdkWithQueries = Path.join([root, "sdk-with-queries"]),
			sdkQueries = Path.join([sdkWithQueries, "queries"]),
			sdkWithoutQueries = Path.join([root, "sdk-without-queries"]),
			previousEnv = Sys.getEnv("HAXEON_QUERY_STORE_BASE");
		FileSystem.createDirectory(sdkWithQueries);
		FileSystem.createDirectory(sdkQueries);
		FileSystem.createDirectory(sdkWithoutQueries);
		function baseFlags(args:Array<String>):Array<String>
			return [for (arg in args) if (StringTools.startsWith(arg, "--query-store-base=")) arg];
		try {
			Sys.putEnv("HAXEON_QUERY_STORE_BASE", "");
			var autoDetected = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithQueries));
			expect(autoDetected.length == 1 && autoDetected[0] == "--query-store-base=" + sdkQueries,
				"auto-detects <home>/queries when directory exists: " + autoDetected.join(", "));

			var missingSdk = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithoutQueries));
			expect(missingSdk.length == 0,
				"does not add --query-store-base when <home>/queries does not exist: " + missingSdk.join(", "));

			Sys.putEnv("HAXEON_QUERY_STORE_BASE", "/custom/env/store");
			var fromEnv = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithQueries));
			expect(fromEnv.length == 1 && fromEnv[0] == "--query-store-base=/custom/env/store",
				"HAXEON_QUERY_STORE_BASE takes precedence over <home>/queries: " + fromEnv.join(", "));

			var explicit = baseFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--query-store-base=/explicit/store"
			], buildRoot, sdkWithQueries));
			expect(explicit.length == 1 && explicit[0] == "--query-store-base=/explicit/store",
				"explicit --query-store-base= takes precedence over env and <home>/queries: " + explicit.join(", "));

			var explicitOff = baseFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--query-store-base=off"
			], buildRoot, sdkWithQueries));
			expect(explicitOff.length == 1 && explicitOff[0] == "--query-store-base=off",
				"explicit --query-store-base=off is preserved: " + explicitOff.join(", "));
		} catch (error:Dynamic) {
			Sys.putEnv("HAXEON_QUERY_STORE_BASE", previousEnv ?? "");
			throw error;
		}
		Sys.putEnv("HAXEON_QUERY_STORE_BASE", previousEnv ?? "");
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
