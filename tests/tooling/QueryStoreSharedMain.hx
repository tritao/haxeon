import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.driver.QueryStoreFiles;
import platform.HostFiles;
import runtime.SystemRandom;
import std.bytes.Bytes;

/**
 * Sessions that share a query store with others, which may discard it, or write it anew, between two of their builds: a segment of
 * what changed goes only after the segment it was made from, whatever their numbers, and a store with a segment missing is not
 * read past it. A session that starts from the store then writes the module a session without one writes.
 */
class QueryStoreSharedMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/query-store-shared-test-" + SystemRandom.next(0x3fffffff),
			stores = root + "/stores";
		HostFiles.createDirectory(root);

		// `first` wrote segment 1; the store goes, and `second`, which called its functions otherwise, writes another segment 1.
		var first = new CompilerSession(), second = new CompilerSession();
		build(root, stores, first, "early", 1);
		var store = QueryStoreFiles.stores(stores)[0];
		QueryStoreFiles.discard(store);
		build(root, stores, second, "late", 2);
		expect(QueryStoreFiles.count(store) == 1, "the second session starts the store again");
		build(root, stores, first, "early", 3);
		expect(QueryStoreFiles.count(store) == 1, "a session whose segment is gone writes the store whole");
		checkRestart(root, stores, "early", 3, "after the store was started again");
		checkRestart(root, stores, "late", 4, "after an edit of a store started again");
	}

	/** Builds with a new session that loads the store, and with one that has none: both write the same module. */
	static function checkRestart(root:String, stores:String, name:String, value:Int, when:String):Void {
		var stored = build(root, stores, new CompilerSession(), name, value),
			fresh = build(root, null, new CompilerSession(), name, value);
		expect(stored.compare(fresh) == 0,
			'a session that loads the store writes another module than a fresh one $when');
	}

	/** The module a build writes whose helper is `name`, and what it is called with `value`; `stores` null keeps no store. */
	static function build(root:String, stores:Null<String>, session:CompilerSession, name:String, value:Int):Bytes {
		HostFiles.writeText(root + "/Main.hx", "class Main {\n"
			+ '  static function $name(by:Int):Int { var sum = 0; for (i in 0...by) sum += i * $value; return sum; }\n'
			+ '  public static function main():Void println($name(${value + 7}));\n'
			+ "}\n");
		var arguments = ["--target=hl", "--entry=Main", "--root=" + root, "--output=" + root + "/main.hl"];
		if (stores != null)
			arguments.push("--build-cache=" + stores);
		var request = CompilerArguments.parse(arguments.concat([root + "/Main.hx"]));
		CompilerDriver.compile(request, _ -> {}, session);
		session.saveQueryStore(request);
		return HostFiles.readBytes(root + "/main.hl");
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
