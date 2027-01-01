import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerRequest.QueryStoreMode;
import compiler.driver.CompilerSession;
import compiler.query.QueryStoreFiles;
import platform.HostFiles;
import runtime.DynamicAccess;
import runtime.SystemRandom;

/**
 * A compile session's query store on disk (`--build-cache`, ADR 0025): a session writes it after a build it answered (the compile
 * server once requests pause, `deferQueryStore`), a segment of what
 * changed while it is in step with the store; a session that starts again loads it and goes on adding segments; a session of
 * another configuration keeps a store of its own beside it. A store read only (`QueryStoreMode.Read`) is loaded, never written.
 */
class QueryStoreSessionMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/query-store-session-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var main = root + "/Main.hx", stores = root + "/stores";
		// A build of `value`, which writes the store unless `stored` is false, or only reads it when `readOnly`.
		function build(session:CompilerSession, value:Int, ?define:String,
				?stored:Bool, readOnly:Bool = false, deferred:Bool = false):compiler.Compiler.CompileResult {
			HostFiles.writeText(main, "class Main {\n"
				+ "  static function scale(by:Int):Int return by * " + value + ";\n"
				+ "  public static function main():Void println(scale(2));\n"
				+ "}\n");
			var arguments = ["--target=hl", "--entry=Main", "--root=" + root, "--output=" + root + "/main.hl"];
			if (stored != false)
				arguments.push("--build-cache=" + stores);
			if (define != null)
				arguments.push("--define=" + define);
			var request = CompilerArguments.parse(arguments.concat([main]));
			if (stored != false && readOnly) {
				var copy = DynamicAccess.copy(request);
				if (copy != null) {
					request = copy;
					DynamicAccess.setField(request, "queryStore", QueryStoreMode.Read(stores));
				}
			}
			var result = CompilerDriver.compile(request, _ -> {}, session);
			// What the one-shot compiler does once a build is answered; the compile server defers it to a pause.
			if (deferred)
				session.deferQueryStore(request);
			else if (stored != false)
				session.saveQueryStore(request);
			return result;
		}

		var first = new CompilerSession();
		build(first, 1);
		expect(QueryStoreFiles.stores(stores).length == 1, "the first build writes one store");
		var store = QueryStoreFiles.stores(stores)[0];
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
		var edited = HostFiles.readBytes(root + "/main.hl");
		build(new CompilerSession(), 3, null, false);
		expect(HostFiles.readBytes(root + "/main.hl").compare(edited) == 0,
			"an edit built after a restart writes another module than a fresh build of the same sources");

		// A store read only is loaded and never written: the edit lowers only what changed, and the store keeps its segments.
		var count = QueryStoreFiles.count(store), read = build(new CompilerSession(), 4, null, true, true).metrics;
		expect(read.linkedFunctions > 0, "a session that reads the store reuses its lowered functions");
		expect(QueryStoreFiles.count(store) == count, "a session that reads the store does not write it");

		// Another configuration is another store, beside this one.
		build(new CompilerSession(), 3, "other");
		expect(QueryStoreFiles.stores(stores).length == 2 && QueryStoreFiles.count(store) == count,
			"a session of another configuration writes a store of its own and leaves this one");

		// The compile server leaves the write to a pause: a deferred store is written when the session is asked to, once for the
		// builds before, and before the session drops its compiler.
		var before = QueryStoreFiles.stores(stores), deferring = new CompilerSession();
		build(deferring, 5, "deferred", true, false, true);
		build(deferring, 6, "deferred", true, false, true);
		expect(QueryStoreFiles.stores(stores).length == before.length && deferring.hasDeferredQueryStore(),
			"a deferred store is not written by the build");
		expect(deferring.saveDeferredQueryStore() == null && !deferring.hasDeferredQueryStore(),
			"a deferred store writes");
		var deferredStore =
			[for (directory in QueryStoreFiles.stores(stores)) if (before.indexOf(directory) < 0) directory];
		expect(deferredStore.length == 1 && QueryStoreFiles.count(deferredStore[0]) == 1,
			"the deferred builds write one store, with one segment");
		build(deferring, 7, "deferred", true, false, true);
		deferring.reset();
		expect(QueryStoreFiles.count(deferredStore[0]) == 2,
			"a session writes a deferred store before it drops its compiler");

		// A store is the session kept on disk, so it keeps the session even where the compile would let it go.
		expect(CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--no-keep-session",
			"--build-cache=" + stores,
			main
		])
			.options.keepSession,
			"a query store keeps the session");
		expect(CompilerArguments.parse(["--target=hl", "--entry=Main", "--root=" + root, "--build-cache=off",
			main]).queryStore.match(Off),
			"--build-cache=off keeps no store");

		restartKeepsSetUpHelperOpenings(root);
		restartParsesSkippedBodiesOnce(root);
	}

	/**
	 * A field of an enum type has the program's set-up ask for what reads its values' arguments, which boxes a function argument
	 * there as `Dynamic` and so opens the shapes it takes. A restarted body edit keeps the declaration and asks for nothing again: the shape
	 * has to stay open, or every function that reads it is typed again.
	 */
	static function restartKeepsSetUpHelperOpenings(root:String):Void {
		var directory = root + "/openings", stores = directory + "/stores";
		HostFiles.createDirectory(directory);
		var main = directory + "/Main.hx", model = directory + "/Model.hx";
		HostFiles.writeText(model, "enum Entry { Named(read:({name:String}) -> String); }\n"
			+ "class Holder {\n"
			+ "  public var entry:Null<Entry>;\n"
			+ "  public function new() {}\n"
			+ "}\n"
			+ "class Model {\n"
			+ "  public static function describe():String {\n"
			+ "    final info = {name: \"a\"};\n"
			+ "    new Holder().entry = Named(value -> value.name);\n"
			+ "    return info.name;\n"
			+ "  }\n"
			+ "}\n");
		function build(value:Int):compiler.Compiler.CompileResult {
			HostFiles.writeText(main, "import Model;\n"
				+ "function main():Void {\n"
				+ "  println(Model.describe());\n"
				+ "  println(" + value + ");\n"
				+ "}\n");
			var session = new CompilerSession(),
				request = CompilerArguments.parse([
					"--target=hl",
					"--entry=Main",
					"--root=" + directory,
					"--output=" + directory + "/main.hl",
					"--build-cache=" + stores,
					main,
					model
				]),
				result = CompilerDriver.compile(request, _ -> {}, session);
			session.saveQueryStore(request);
			return result;
		}
		build(1);
		var retyped = build(2).metrics.retypedFunctions;
		expect(retyped == 1, 'a restarted body edit typed $retyped functions, where it types the edited one');
	}

	/**
	 * A restarted edit that opens a shape (ADR 0040) types its readers again, in modules the restart parsed without their
	 * bodies. The first such body abandons the skipped parses: the build starts again once and parses whole every module it
	 * parses, rather than once for each reader's module. A record that already opens another shape keeps the edit from being
	 * the program's first opening, which would also reach the library's dynamic access.
	 */
	static function restartParsesSkippedBodiesOnce(root:String):Void {
		var directory = root + "/skipped", stores = directory + "/stores";
		HostFiles.createDirectory(directory);
		var readers = [for (index in 0...12) "Reader" + index], main = directory + "/Main.hx", sources = [main];
		function module(name:String, shape:String, type:String, field:String):Void {
			var path = directory + "/" + name + ".hx";
			HostFiles.writeText(path, "class " + name + " {\n"
				+ "  public static function read(value:" + shape + "):" + type + " {\n"
				+ "    return value." + field + ";\n"
				+ "  }\n"
				+ "}\n");
			sources.push(path);
		}
		module("Seed", "{tag:Int}", "Int", "tag");
		for (reader in readers)
			module(reader, "{name:String}", "String", "name");
		function build(opens:Bool, stored:Bool):compiler.Compiler.CompileResult {
			HostFiles.writeText(main, "import Seed;\n"
				+ [for (reader in readers) "import " + reader + ";\n"].join("")
				+ "function main():Void {\n"
				+ "  var seed = {tag: 1, other: 2};\n"
				+ "  println(Seed.read(seed));\n"
				+ [for (reader in readers) "  println(" + reader + ".read({name: \"a\"}));\n"].join("")
				+ (opens ? "  var wide = {name: \"b\", other: 1};\n  println(Reader0.read(wide));\n" : "")
				+ "}\n");
			var arguments = ["--target=hl", "--entry=Main", "--root=" + directory,
				"--output=" + directory + "/main.hl"];
			if (stored)
				arguments.push("--build-cache=" + stores);
			var session = new CompilerSession(),
				request = CompilerArguments.parse(arguments.concat(sources)),
				result = CompilerDriver.compile(request, _ -> {}, session);
			if (stored)
				session.saveQueryStore(request);
			return result;
		}
		build(false, true);
		var restarted = build(true, true).metrics, written = HostFiles.readBytes(directory + "/main.hl");
		expect(restarted.bodyRestarts == 1,
			'a restarted edit that opens a shape started again ${restarted.bodyRestarts} times for skipped bodies, where it starts again once');
		build(true, false);
		expect(HostFiles.readBytes(directory + "/main.hl").compare(written) == 0,
			"a restarted edit that opens a shape writes another module than a fresh build of the same sources");
	}

	/** The size of the store's segment at `index`, oldest first. */
	static function segmentSize(store:String, index:Int):Int {
		var names = [for (name in HostFiles.readDirectory(store)) if (name.endsWith(".segment")) name];
		std.Comparison.sort(names);
		return HostFiles.readBytes(store + "/" + names[index]).length;
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
