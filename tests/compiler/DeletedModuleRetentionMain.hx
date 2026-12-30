import compiler.CompileOptions;
import compiler.Compiler;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.driver.QueryStoreFiles;
import compiler.ir.IrSymbol;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.bytes.Bytes;

/**
 * A session that adds modules and deletes them again keeps none of what it made of them: their units' records, IR facts, functions
 * and type descriptors go with the build that takes the deletion (`SessionState.forgetRemovedModules`), and what stays compiles
 * as before (`--check-reuse`). A session that publishes keeps the descriptors, whose identities a running program holds.
 *
 * The names of what was deleted stay numbered for as long as the process. The store a session leaves for the process that takes its
 * place (`CompilerSession.outgrown`) holds none of them, and that process compiles as if the modules had never been.
 */
class DeletedModuleRetentionMain {
	static final without = "class Main { public static function main():Int return 1; }";

	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({checkReuse: true});
		var kept = -1, entries:Map<String, Int> = [];
		for (round in 0...ROUNDS) {
			cycle(compiler, round);
			var name = 'Extra$round', state = compiler.state, facts = state.declarationFacts;
			expect(compiler.types.get(name) == null, 'the descriptor of $name');
			for (id in facts.unitCandidates(name)) {
				var record = facts.unitRecord(id);
				expect(record == null || record.module != name, 'the record of ${facts.name(id)}');
			}
			var scope = @:privateAccess state.sessionScope;
			scope.stageMemos.releaseScratch();
			for (fn in @:privateAccess scope.stageMemos.functions.byKey)
				expect(fn == null || !fn.name.startsWith(name), 'the function ${fn?.name}');
			var facts = scope.unitIrFacts.memoryUsage().liveEntries + scope.demandEdges.memoryUsage().liveEntries;
			// The first round makes what the program needs of the standard library.
			if (round > 0)
				expect(facts == kept, '${facts - kept} more IR facts');
			kept = facts;
			for (kind in state.queries.registeredKinds()) {
				var used = kind.memoryUsage();
				// Its sweep waits until more facts are unread than read.
				if (used.name == "ir-stage-facts")
					continue;
				if (round > SETTLED)
					expect(used.liveEntries == entries.get(used.name),
						'${used.liveEntries - (entries.get(used.name) ?? 0)} more entries of ${used.name}');
				entries.set(used.name, used.liveEntries);
			}
		}
		// The same name again is a module as any other.
		cycle(compiler, 0);

		moved(compiler);

		var live = new Compiler("stdlib");
		live.enablePublicationTracking();
		cycle(live, 0);
		if (live.types.get("Extra0") == null)
			throw "a session that publishes let go of a deleted type's identity";
		replaced();
		println("PASS: a session keeps nothing it made of a deleted module");
	}

	/** A type that another module declares once its own is deleted, in one edit, is the program's still. */
	static function moved(compiler:Compiler):Void {
		var type = "class Moved { var held:Int; public function new(held:Int) this.held = held;"
			+ " public function sum(depth:Int):Int return depth <= 0 ? 0 : held + sum(depth - 1); }";
		compiler.update("Moved.hx", type);
		compiler.update("Other.hx", "class Other { public static function one():Int return 1; }");
		compiler.update("Main.hx",
			"class Main { public static function main():Int return new Moved(4).sum(9) + Other.one(); }");
		build(compiler);
		compiler.remove("Moved.hx");
		compiler.update("Other.hx", "class Other { public static function one():Int return 1; } " + type);
		compiler.update("Main.hx",
			"import Other.Moved; class Main { public static function main():Int return new Moved(4).sum(9) + Other.one(); }");
		var program = build(compiler).ir;
		if (compiler.types.get("Moved") == null)
			throw "a session let go of the descriptor of a type that moved to another module";
		if ([for (fn in program.functions) if (fn.name == "Moved.sum") fn].length != 1)
			throw "a type that moved to another module lost a method";
		for (name in ["Moved.sum", "Moved.new"])
			if (compiler.state.irGeneration.kept(IrSymbol.of(name).id) == null)
				throw 'a session let go of what it made of $name, which moved to another module';
		// A build after it starts from what the last one kept.
		compiler.update("Main.hx",
			"import Other.Moved; class Main { public static function main():Int return new Moved(5).sum(9) + Other.one(); }");
		build(compiler);
		compiler.remove("Other.hx");
		compiler.update("Main.hx", without);
		build(compiler);
	}

	/** How many modules are added and deleted in one session. */
	static inline final ROUNDS = 24;

	/** The round after which every kind holds what the program without the module needs. */
	static inline final SETTLED = 1;

	/** A session that outgrew its program leaves a store without the deleted names, which another starts from. */
	static function replaced():Void {
		var root = HostFiles.fullPath(".") + "/out/deleted-module-retention-" + SystemRandom.next(0x3fffffff),
			stores = root + "/stores",
			session = new CompilerSession(),
			added:Array<String> = [];
		HostFiles.createDirectory(root);
		var before = buildFiles(root, stores, session, added);
		session.saveDeferredQueryStore();
		var first = factsOf(session).countUnread();
		require(!session.outgrown(1), "a session is replaced though nothing was deleted");
		for (round in 0...ROUNDS) {
			added.push(numbered(round));
			buildFiles(root, stores, session, added);
			added.pop();
			buildFiles(root, stores, session, added);
		}
		var request = requestOf(root, stores, added), store = QueryStoreFiles.stores(stores)[0];
		require(factsOf(session).countUnread() >= ROUNDS, '$ROUNDS deleted modules leave too few names to test with');
		session.saveQueryStore(request);
		require(around(store, "Extra") != null,
			"a store that extends another names no deleted module: this test would miss one that does");
		session.saveQueryStore(request, true);
		require(QueryStoreFiles.count(store) == 1, "the last store of a session extends another");
		// Some stages drop what they made of the last deleted function only once a build adds another.
		for (round in 0...ROUNDS - 1) {
			var left = around(store, numbered(round));
			require(left == null, 'the last store of a session names a deleted module: $left');
		}
		var next = new CompilerSession(), after = buildFiles(root, stores, next, added);
		require(before.compare(after) == 0, "a session that starts from another's last store writes another module");
		require(factsOf(next).countUnread() <= first + ROUNDS,
			"a session that starts from another's last store has its unread facts");
		// What was deleted comes back as a module like any other, and the session goes on.
		added.push(numbered(0));
		var again = buildFiles(root, stores, next, added);
		require(again.compare(buildFiles(root, null, new CompilerSession(), added)) == 0,
			"a module that comes back after the session was replaced compiles to another program");
	}

	/** The name of the module of `round`, which is in no other's. */
	static function numbered(round:Int):String
		return "Extra" + ValueText.of(round).padStart(3, "0");

	static function factsOf(session:CompilerSession):compiler.semantic.DeclarationFacts {
		var active = @:privateAccess session.compiler;
		if (active == null)
			throw "the session has no compiler";
		return active.state.declarationFacts;
	}

	static function require(value:Bool, message:String):Void
		if (!value)
			throw message;

	/** Where a segment of the store in `directory` contains `name`: the text around it, or null for a store without it. */
	static function around(directory:String, name:String):Null<String> {
		var wanted = Bytes.ofString(name);
		for (path in QueryStoreFiles.newestFirst(directory)) {
			var bytes = HostFiles.readBytes(path);
			for (at in 0...bytes.length - wanted.length) {
				var length = 0;
				while (length < wanted.length && bytes.get(at + length) == wanted.get(length))
					length++;
				if (length == wanted.length) {
					var text = new std.text.StringBuilder(), first = at < 48 ? 0 : at - 48;
					for (near in first...(at + 48 < bytes.length ? at + 48 : bytes.length)) {
						var byte = bytes.get(near);
						text.appendChar(byte < 32 || byte > 126 ? ".".code : byte);
					}
					return text.toString();
				}
			}
		}
		return null;
	}

	static function requestOf(root:String, stores:Null<String>, added:Array<String>):compiler.driver.CompilerRequest {
		var arguments = ["--target=hl", "--entry=Main", "--root=" + root, "--output=" + root + "/main.hl"];
		if (stores != null)
			arguments.push("--build-cache=" + stores);
		return CompilerArguments.parse(arguments.concat([for (name in added.concat(["Main"])) root + "/" + name
			+ ".hx"]));
	}

	/** The module of a program of files that uses the modules `added`, whose store is left to write. */
	static function buildFiles(root:String, stores:Null<String>, session:CompilerSession, added:Array<String>):Bytes {
		for (name in added)
			HostFiles.writeText('$root/$name.hx',
				'class $name { var held:Int; public function new(held:Int) this.held = held;'
				+ ' public function sum(depth:Int):Int return depth <= 0 ? 0 : held + sum(depth - 1); }');
		HostFiles.writeText(root + "/Main.hx", "class Main { public static function main():Void println(1"
			+ [for (name in added) ' + new $name(3).sum(9)'].join("") + "); }");
		var request = requestOf(root, stores, added);
		CompilerDriver.compile(request, _ -> {}, session);
		session.deferQueryStore(request);
		return HostFiles.readBytes(root + "/main.hl");
	}

	/** Builds the program with a module of its own number added, and again without it. */
	static function cycle(compiler:Compiler, number:Int):Void {
		compiler.update('Extra$number.hx',
			'class Extra$number { var held:Int; public function new(held:Int) this.held = held;'
			+ ' public function sum(depth:Int):Int return depth <= 0 ? 0 : held + sum(depth - 1); }');
		compiler.update("Main.hx",
			'class Main { public static function main():Int return new Extra$number(${number + 3}).sum(9); }');
		var added = build(compiler);
		if ([for (fn in added.ir.functions) if (fn.name.startsWith('Extra$number.')) fn].length == 0)
			throw 'the build with Extra$number compiles none of it: '
				+ [for (fn in added.ir.functions) fn.name].slice(0, 20).join(" ");
		compiler.remove('Extra$number.hx');
		compiler.update("Main.hx", without);
		build(compiler);
	}

	/** Builds the program, and takes the build as published where the session publishes. */
	static function build(compiler:Compiler):CompileResult {
		var result = compiler.compile("Main");
		if (compiler.publicationStatus().tracking)
			compiler.acknowledgePublication(result.revision);
		return result;
	}

	static function expect(gone:Bool, what:String):Void
		if (!gone)
			throw 'a session keeps $what after its module was deleted';
}
