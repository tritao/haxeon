import compiler.tools.CompilerArguments;
import compiler.tools.CompilerDriver;
import compiler.tools.CompilerSession;
import compiler.tools.QueryStoreFiles;
import sys.FileSystem;
import sys.io.File;

/**
 * A compile session's query store on disk (`--query-store`, ADR 0025): a session writes it after each build it answered, a segment of what
 * changed while it is in step with the store; a session that starts again loads it and goes on adding segments; a session of
 * another configuration does not load it and writes its own in its place.
 */
class QueryStoreSessionMain {
	static function main():Void {
		var root = FileSystem.fullPath(".") + "/out/query-store-session-test-" + Std.random(0x3fffffff);
		FileSystem.createDirectory(root);
		var main = root + "/Main.hx", store = root + "/store";
		// A build of `value`, which writes the store unless `stored` is false.
		function build(session:CompilerSession, value:Int, ?define:String,
				?stored:Bool):compiler.Compiler.CompileResult {
			File.saveContent(main, "class Main {\n"
				+ "  static function scale(by:Int):Int return by * " + value + ";\n"
				+ "  public static function main():Void Sys.println(scale(2));\n"
				+ "}\n");
			var arguments = ["--target=hl", "--entry=Main", "--root=" + root, "--output=" + root + "/main.hl"];
			if (stored != false)
				arguments.push("--query-store=" + store);
			if (define != null)
				arguments.push("--define=" + define);
			var request = CompilerArguments.parse(arguments.concat([main]));
			var result = CompilerDriver.compile(request, _ -> {}, session);
			// What the compile server and the one-shot compiler do once a build is answered.
			if (stored != false)
				session.saveQueryStore(request);
			return result;
		}

		var first = new CompilerSession();
		build(first, 1);
		expect(QueryStoreFiles.count(store) == 1, "the first build writes the store");
		var whole = segmentSize(store, 0);
		build(first, 1);
		expect(QueryStoreFiles.count(store) == 1, "a build that changes nothing writes no segment");
		build(first, 2);
		expect(QueryStoreFiles.count(store) == 2, "an edit adds a segment");

		// A session that starts again loads the store: the same sources lower no function, as the module takes each lowered
		// function the store holds.
		var restarted = new CompilerSession(), same = build(restarted, 2).metrics;
		expect(same.linkedFunctions > 0 && same.linkedFunctions == same.moduleFunctions,
			'a restarted build lowered ${same.moduleFunctions - same.linkedFunctions} of ${same.moduleFunctions} functions again');
		// What it writes is what changed since, after the segments there.
		var segments = QueryStoreFiles.count(store);
		build(restarted, 3);
		expect(QueryStoreFiles.count(store) == segments + 1, "a restarted session adds to the store it loaded");
		expect(segmentSize(store, segments) < whole, "a restarted session writes a segment, not the whole store");
		// An edit built from a loaded store writes the module a fresh session writes for the edited sources.
		var edited = File.getBytes(root + "/main.hl");
		build(new CompilerSession(), 3, null, false);
		expect(File.getBytes(root + "/main.hl").compare(edited) == 0,
			"an edit built after a restart writes another module than a fresh build of the same sources");

		// Another configuration is another store: it does not load this one and replaces it.
		build(new CompilerSession(), 3, "other");
		expect(QueryStoreFiles.count(store) == 1, "a session of another configuration replaces the store");

		// A store is the session kept on disk, so it keeps the session even where the compile would let it go.
		expect(CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--no-keep-session",
			"--query-store=" + store,
			main
		])
			.options.keepSession,
			"a query store keeps the session");
	}

	/** The size of the store's segment at `index`, oldest first. */
	static function segmentSize(store:String, index:Int):Int {
		var names = [for (name in FileSystem.readDirectory(store)) if (StringTools.endsWith(name, ".segment")) name];
		names.sort(Reflect.compare);
		return File.getBytes(store + "/" + names[index]).length;
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
