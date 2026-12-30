using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler.CompileResult;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.bytes.Bytes;

/**
 * The files a request names are the program's, not the session's identity: a session takes a file added to the manifest, one
 * removed from it, one renamed and one deleted under a root as it takes an edit, typing again only what reads them, and builds
 * the module a new session builds from the same files (`--check-reuse` compares the frontend too). A build that fails on such a
 * change leaves the session where it was. A query store outlives a change to the files, and answers only a build of the same
 * files from its stored result.
 */
class SourceManifestChangeMain {
	static var root:String = "";

	static function main():Void {
		root = HostFiles.fullPath(".") + "/out/source-manifest-change-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		testWarmSession();
		testQueryStore();
		println("PASS: adding, removing and renaming source files keeps the session warm and builds what a new session builds");
	}

	static function testWarmSession():Void {
		var dir = root + "/warm";
		HostFiles.createDirectory(dir);
		HostFiles.createDirectory(dir + "/tools");
		save(dir, "Main.hx", "class Main { public static function main():Int return Util.value() + Helper.value(); }");
		save(dir, "Util.hx", "class Util { public static function value():Int return 1; }");
		save(dir, "Helper.hx", "class Helper { public static function value():Int return 2; }");
		var session = new CompilerSession(), files = ["Main.hx", "Util.hx", "Helper.hx"];
		// Two roots throughout: a file moves between them without the session's roots changing.
		var roots = ["--root=" + dir + "/tools"];

		var first = build(session, dir, files, roots);
		expect(first.failure == null, "the first build builds: " + first.failure);
		expect(!first.reused, "the first build starts the session");

		// An added file nothing reads changes no function.
		save(dir, "Extra.hx", "class Extra { public static function value():Int return 4; }");
		files.push("Extra.hx");
		var added = buildSame(session, dir, files, "an added file", roots);
		expect(added.result.retyped.length == 0,
			"an added file nothing reads types nothing again: " + added.result.retyped);

		// A read of the added file types only its reader.
		save(dir, "Main.hx",
			"class Main { public static function main():Int return Util.value() + Helper.value() + Extra.value(); }");
		var used = buildSame(session, dir, files, "a use of the added file", roots);
		expectUntyped(used.result, "Util.value", "a use of the added file");

		// A file that leaves the manifest and the disk while something reads it fails the build, and the session stays as it was.
		HostFiles.deleteFile(dir + "/Extra.hx");
		files.remove("Extra.hx");
		var broken = build(session, dir, files, roots);
		expect(broken.failure != null, "a build without a file its program reads fails");
		expect(fresh(dir, files, roots).failure != null, "a new session fails the same build");
		save(dir, "Extra.hx", "class Extra { public static function value():Int return 4; }");
		files.push("Extra.hx");
		var restored = buildSame(session, dir, files, "the file restored after a failed build", roots);
		expect(restored.result.artifact.hashLink().hashLinkBytes().toBytes()
			.compare(used.result.artifact.hashLink().hashLinkBytes().toBytes()) == 0,
			"the build after the failed one is the build before it");

		// Removing the file with its reader's use.
		HostFiles.deleteFile(dir + "/Extra.hx");
		files.remove("Extra.hx");
		save(dir, "Main.hx", "class Main { public static function main():Int return Util.value() + Helper.value(); }");
		var removed = buildSame(session, dir, files, "a removed file", roots);
		expectUntyped(removed.result, "Util.value", "a removed file");

		// A renamed file: its module goes, the new one comes, and its reader is typed against it.
		HostFiles.rename(dir + "/Util.hx", dir + "/Utility.hx");
		save(dir, "Utility.hx", "class Utility { public static function value():Int return 1; }");
		files.remove("Util.hx");
		files.push("Utility.hx");
		save(dir, "Main.hx",
			"class Main { public static function main():Int return Utility.value() + Helper.value(); }");
		var renamed = buildSame(session, dir, files, "a renamed file", roots);
		expectUntyped(renamed.result, "Helper.value", "a renamed file");

		// A file moved to another root keeps its module: nothing reads it as another.
		HostFiles.rename(dir + "/Helper.hx", dir + "/tools/Helper.hx");
		files.remove("Helper.hx");
		files.push("tools/Helper.hx");
		var moved = buildSame(session, dir, files, "a file moved between roots", roots);
		expectUntyped(moved.result, "Utility.value", "a file moved between roots");
		var movedBack = buildSame(session, dir, files, "the same build again", roots);
		expect(movedBack.result.retyped.length == 0, "the same files again type nothing: " + movedBack.result.retyped);

		// A file left on disk under a root but gone from the manifest is found there, as a new session finds it.
		HostFiles.rename(dir + "/tools/Helper.hx", dir + "/Helper.hx");
		files.remove("tools/Helper.hx");
		files.push("Helper.hx");
		buildSame(session, dir, files, "the file moved back", roots);
		files.remove("Helper.hx");
		var lazy = buildSame(session, dir, files, "a file left on disk under a root", roots);
		expectUntyped(lazy.result, "Utility.value", "a file left on disk under a root");

		// A file loaded from a root that is deleted leaves the program; one that reads it fails as in a new session, and the
		// session goes on once it is back.
		HostFiles.rename(dir + "/Helper.hx", dir + "/Helper.saved");
		var deleted = build(session, dir, files, roots);
		expect(deleted.failure != null && deleted.reused,
			"a deleted file read from a root fails the build in the warm session");
		HostFiles.copy(dir + "/Helper.saved", dir + "/Helper.hx");
		buildSame(session, dir, files, "a file read from a root, back after its deletion", roots);
		save(dir, "Main.hx", "class Main { public static function main():Int return Utility.value(); }");
		HostFiles.deleteFile(dir + "/Helper.hx");
		var unread = buildSame(session, dir, files, "a deleted file read from a root, no longer read", roots);
		expectUntyped(unread.result, "Utility.value", "a deleted file read from a root");
	}

	/**
	 * A query store is one store across a change to the files: a new session loads it with another file added or removed, and
	 * builds what a session without the store builds. Its stored result answers only the files it was built from.
	 */
	static function testQueryStore():Void {
		var dir = root + "/store";
		HostFiles.createDirectory(dir);
		save(dir, "Main.hx", "class Main { public static function main():Int return Util.value(); }");
		save(dir, "Util.hx", "class Util { public static function value():Int return 1; }");
		save(dir, "Extra.hx", "class Extra { public static function value():Int return 4; }");
		var store = ["--build-cache=" + dir + "/cache"];
		function stored(files:Array<String>):{answered:Bool, restored:Bool, bytes:Bytes} {
			// As a one-shot build (`CompilerDriver.compileOnce`), keeping the result to see what the store restored.
			var request = CompilerArguments.parse(arguments(dir, files, "main.hl", store)),
				session = new CompilerSession(),
				answer = session.storedBuild(request),
				restored:Null<String> = null;
			if (answer == null) {
				var result = CompilerDriver.compile(request, _ -> {}, session);
				session.recordBuild(request, result);
				restored = result.metrics.storedModulesRestored;
			}
			session.saveOneShotQueryStore(request);
			return {
				answered: answer != null,
				restored: restored != null && !restored.startsWith("0 "),
				bytes: HostFiles.readBytes(dir + "/main.hl")
			};
		}
		function same(files:Array<String>, label:String):{answered:Bool, restored:Bool, bytes:Bytes} {
			var built = stored(files), expected = fresh(dir, files);
			expect(expected.failure == null, label + ": a new session builds: " + expected.failure);
			expect(built.bytes.compare(HostFiles.readBytes(dir + "/fresh.hl")) == 0,
				label + ": the store's build is a new session's");
			return built;
		}
		var files = ["Main.hx", "Util.hx"];
		expect(!same(files, "the first build").answered, "the first build is built");
		expect(same(files, "the same files").answered, "the same files are answered by the stored result");
		files.push("Extra.hx");
		var added = same(files, "an added file");
		expect(!added.answered, "an added file is not answered by the stored result of the files before it");
		expect(added.restored, "an added file restores the unchanged modules from the store");
		expect(same(files, "the added file again").answered, "the same files after the addition are answered");
		files.remove("Extra.hx");
		var removed = same(files, "a removed file");
		expect(!removed.answered,
			"a removed file, still on disk, is not answered by the stored result of the files with it");
		expect(removed.restored, "a removed file restores the unchanged modules from the store");
		var stores = [for (entry in HostFiles.readDirectory(dir + "/cache"))
			if (HostFiles.isDirectory(dir + "/cache/" + entry)) entry];
		expect(stores.length == 1, "one store serves every set of files: " + stores);
	}

	static function arguments(dir:String, files:Array<String>, output:String, ?extra:Array<String>):Array<String> {
		var args = [
			"--target=hl",
			"--entry=Main",
			"--root=" + dir,
			"--check-reuse",
			"--verbosity=normal",
			"--output=" + dir + "/" + output
		];
		if (extra != null)
			for (arg in extra)
				args.push(arg);
		for (file in files)
			args.push(dir + "/" + file);
		return args;
	}

	static function build(session:CompilerSession, dir:String, files:Array<String>, ?extra:Array<String>,
			output = "main.hl"):{
				result:Null<CompileResult>,
				failure:Null<String>,
				reused:Bool
			} {
		var reused = false;
		try {
			var result = CompilerDriver.compile(CompilerArguments.parse(arguments(dir, files, output, extra)),
				message -> {
					if (message == "reusing compiler session")
						reused = true;
				}, session);
			return {result: result, failure: null, reused: reused};
		} catch (error:compiler.core.InternalError) {
			throw error;
		} catch (error:Dynamic) {
			return {result: null, failure: ValueText.of(error), reused: reused};
		}
	}

	/** The build of a new session, to an output of its own. */
	static function fresh(dir:String, files:Array<String>, ?extra:Array<String>)
		return build(new CompilerSession(), dir, files, extra, "fresh.hl");

	/** Builds in `session`, which must stay warm, and checks the module is the one a new session builds from the same files. */
	static function buildSame(session:CompilerSession, dir:String, files:Array<String>, label:String,
			?extra:Array<String>):{
				result:CompileResult,
				reused:Bool
			} {
		var warm = build(session, dir, files, extra), cold = fresh(dir, files, extra);
		expect(warm.failure == null, label + ": the warm build builds: " + warm.failure);
		expect(cold.failure == null, label + ": a new session builds: " + cold.failure);
		expect(warm.reused, label + ": the session stays warm");
		var warmResult:CompileResult = Needed.present(warm.result, "warm.result"),
			coldResult:CompileResult = Needed.present(cold.result, "cold.result");
		expect(warmResult.artifact.hashLink().hashLinkBytes().toBytes()
			.compare(coldResult.artifact.hashLink().hashLinkBytes().toBytes()) == 0,
			label + ": the warm module is a new session's");
		return {result: warmResult, reused: warm.reused};
	}

	static function expectUntyped(result:CompileResult, name:String, label:String):Void
		expect([for (retyped in result.retyped) if (retyped.contains(name)) retyped].length == 0,
			label + ": " + name + " is not typed again: " + result.retyped);

	static function save(dir:String, file:String, text:String):Void
		HostFiles.writeText(dir + "/" + file, text);

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new compiler.core.InternalError("SourceManifestChangeMain: " + message);
}
