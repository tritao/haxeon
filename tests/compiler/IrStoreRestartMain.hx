import compiler.Compiler;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrSymbol;
import compiler.ir.inspect.IrInterpreter;
import compiler.query.QueryStore.StoredQueries;

/**
 * A compile server's restart from its query store (ADR 0025, the step 3 plan's slices 3.1 and 3.3): a fresh compiler that loads
 * the store and builds the same sources gets back the stored IR of every typed function, as the very objects loaded, and the IR
 * stages take their stored memos, so a restart makes nothing in them, as a rebuild of the same code in the session does not; an
 * edited function is made again, and the store's later segments refer to the functions earlier ones hold. A value type's
 * constructor and accessors are among them: the stages' facts about them are function versions, which a store maps.
 */
class IrStoreRestartMain {
	static inline final IDENTITY = "restart test";

	static final SOURCES = [
		"Point.hx"
			=> "class Point { public var x:Int; public var y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } "
			+ "public function sum():Int return x + y; }",
		// Reading an unwritten reference forces post-inline null folding to recreate a body on a checked restart.
		"Shapes.hx" => "class Shapes { public static var hook:Null<Point>; public static var saved:Null<Point>; "
			+ "public static function total(points:Array<Point>):Int { var result = 0; "
			+ "for (point in points) result += point.sum(); saved = hook; return result; } "
			+ "public static function scaled(points:Array<Point>, by:Int):Array<Point> return points.map(p -> new Point(p.x * by, p.y)); }",
		"Pair.hx"
			=> "struct Pair { public var a:Int; public var b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } "
			+ "public function sum():Int return a + b; }",
		"Main.hx" => "function main():Int { var points = [new Point(1, 2), new Point(3, 4)]; "
			+ "var labels = [for (p in points) {name: p.x * 10, value: p.sum()}]; "
			+ "return Shapes.total(Shapes.scaled(points, 2)) + labels.length + new Pair(3, 4).sum(); }"
	];

	static final EDITED_MAIN = "function main():Int { var points = [new Point(1, 2), new Point(3, 4)]; "
		+ "var labels = [for (p in points) {name: p.x * 10, value: p.sum()}]; "
		+ "return Shapes.total(Shapes.scaled(points, 3)) + labels.length + new Pair(3, 4).sum(); }";

	static function main():Void {
		var first = compiler(SOURCES);
		var built = first.compile("Main");
		expect(run(built) == 23, "the first build runs");
		var names = [for (fn in built.ir.functions) fn.name];
		var whole = first.state.queries.save(IDENTITY, true).bytes();
		checkOpcodeHeaders(first, whole, names);
		// A rebuild of the same code in the session makes nothing in the stages: the file's text changes, its code does not, and what
		// every build makes again (the entry point, the initializers) is last build's when made the same.
		first.update("Pair.hx", SOURCES.get("Pair.hx") + "\n");
		var warmRewrites = first.compile("Main").metrics.stageRewrites;
		expect(warmRewrites == 0, 'a rebuild of the same code made $warmRewrites functions in the IR stages');
		first.update("Pair.hx", SOURCES.get("Pair.hx") ?? "");
		first.compile("Main");

		// The same sources after a restart: every function the store holds comes back as the object loaded.
		var restarted = loaded([whole]);
		var stored = storedFunctions(restarted, names);
		expect(Lambda.count(stored) > 0, "the store holds the typed functions' IR");
		update(restarted, SOURCES);
		var rebuilt = restarted.compile("Main");
		expect(run(rebuilt) == 23, "the restarted build runs");
		// The stages' memos were made from the stored functions, so the restarted build takes them all.
		var restartRewrites = rebuilt.metrics.stageRewrites;
		expect(restartRewrites == 0,
			'the restarted build made $restartRewrites functions in the IR stages, of ${built.metrics.stageRewrites} in the first build');
		var kept = 0;
		for (name => fn in stored) {
			expect(restarted.state.irGeneration.kept(IrSymbol.of(name).id) == fn,
				'the restarted build made $name again');
			kept++;
		}
		expect(kept == Lambda.count(stored), "every stored function was checked");

		// An edit after a restart: the edited function is made again, every other is the loaded one.
		var edited = loaded([whole]);
		var before = storedFunctions(edited, names);
		var sources = SOURCES.copy();
		sources.set("Main.hx", EDITED_MAIN);
		update(edited, sources);
		expect(run(edited.compile("Main")) == 27, "the edited build after a restart runs the edit");
		var remade = [];
		for (name => fn in before)
			if (edited.state.irGeneration.kept(IrSymbol.of(name).id) != fn)
				remade.push(name);
		expect(remade.length > 0 && remade.indexOf("Main.main") >= 0,
			'the edited main was made again, remade: $remade');
		expect(remade.length < Lambda.count(before), 'only what the edit changed was made again, remade: $remade');

		// A segment after the whole store: the session builds the edit and writes what changed, which refers to the functions the
		// first segment holds; loading both gives the edited build its functions back.
		first.update("Main.hx", EDITED_MAIN);
		var editedNames = [for (fn in first.compile("Main").ir.functions) fn.name];
		var segment = first.state.queries.save(IDENTITY, false).bytes();
		expect(segment.length < whole.length, "a segment holds what changed, not everything");
		var twice = loaded([whole, segment]);
		var both = storedFunctions(twice, editedNames);
		update(twice, sources);
		expect(run(twice.compile("Main")) == 27, "the build from two segments runs");
		for (name => fn in both)
			expect(twice.state.irGeneration.kept(IrSymbol.of(name).id) == fn,
				'the build from two segments made $name again');

		// Compacting a restarted store (`whole = true`) while loaded bodies are still undecoded writes every kept body under the
		// new segment's numbering: loading the compacted segment again runs the edited build without misbinding any body.
		var compacted = edited.state.queries.save(IDENTITY, true).bytes();
		var fromCompacted = loaded([compacted]);
		update(fromCompacted, sources);
		expect(run(fromCompacted.compile("Main")) == 27, "the build from a compacted restarted store runs");

		// Plain (non-live) builds persist their PipelineSnapshot so an unchanged restart reuses the final IR directly,
		// while `--check-reuse --shift-store-ids` still runs the full pipeline and verifies the persisted snapshot.
		var plainFirst = new Compiler("stdlib");
		plainFirst.livePatching = false;
		update(plainFirst, SOURCES);
		var plainBuilt = plainFirst.compile("Main");
		expect(run(plainBuilt) == 23, "the plain cold build runs");
		var plainWhole = plainFirst.state.queries.save(IDENTITY, true).bytes();
		var plainRestarted = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, [plainWhole]));
		plainRestarted.livePatching = false;
		expect(plainRestarted.storeLoaded, "the plain store loads");
		update(plainRestarted, SOURCES);
		var plainRebuilt = plainRestarted.compile("Main");
		expect(run(plainRebuilt) == 23, "the plain restarted build runs");
		expect(plainRebuilt.metrics.reuse == "ir",
			'the plain restarted build reused ${plainRebuilt.metrics.reuse}, expected "ir"');
		expect(plainRebuilt.metrics.stageRewrites == 0, "the plain restarted build makes no stage rewrites");
		var plainDecoded = plainRebuilt.metrics.storedBodiesDecoded;
		expect(plainDecoded != null && plainDecoded.indexOf("backend=") < 0,
			'the plain restarted backend decoded stored bodies: $plainDecoded');
		var plainChecked = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, [plainWhole], true));
		plainChecked.livePatching = false;
		plainChecked.options = new compiler.CompileOptions({checkReuse: true, shiftStoreIds: true});
		expect(plainChecked.storeLoaded, "the shifted plain store loads");
		update(plainChecked, SOURCES);
		var plainVerified = plainChecked.compile("Main");
		expect(run(plainVerified) == 23, "the checked plain restarted build runs");
		expect(plainVerified.metrics.stageRewrites == 0, "the checked plain restarted build makes no stage rewrites");
		var plainEdited = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, [plainWhole]));
		plainEdited.livePatching = false;
		update(plainEdited, sources);
		var plainEditResult = plainEdited.compile("Main");
		expect(run(plainEditResult) == 27, "the edited plain restarted build runs the edit");
		expect(plainEditResult.metrics.reuse != "ir", "the edited plain restarted build does not reuse stale IR");

		// The segments of an edit hold the snapshot as what changed, whether the process that writes one loaded the snapshot before
		// it or wrote it: a restart from either chain, and from an edit on top of it, reuses the final IR of its last build.
		function restartedReuse(segments:Array<haxe.io.Bytes>, now:Map<String, String>, result:Int,
				what:String):Compiler {
			var restarted = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments));
			restarted.livePatching = false;
			expect(restarted.storeLoaded, '$what loads');
			update(restarted, now);
			var built = restarted.compile("Main");
			expect(run(built) == result, '$what runs');
			expect(built.metrics.reuse == "ir", '$what reused ${built.metrics.reuse}, expected "ir"');
			var decoded = built.metrics.storedBodiesDecoded;
			expect(decoded != null && decoded.indexOf("backend=") < 0,
				'$what backend decoded stored bodies: $decoded');
			return restarted;
		}
		var afterLoad = plainEdited.state.queries.save(IDENTITY, false).bytes();
		restartedReuse([plainWhole, afterLoad], sources, 27, "the build from a loaded snapshot's segment");
		plainFirst.update("Main.hx", EDITED_MAIN);
		plainFirst.compile("Main");
		var afterWrite = plainFirst.state.queries.save(IDENTITY, false).bytes();
		var again = restartedReuse([plainWhole, afterWrite], sources, 27,
			"the build from a written snapshot's segment");
		update(again, SOURCES);
		expect(run(again.compile("Main")) == 23, "the undone edit runs");
		var undone = again.state.queries.save(IDENTITY, false).bytes();
		restartedReuse([plainWhole, afterWrite, undone], SOURCES, 23, "the build from three segments");

		// A store of another identity is not loaded.
		expect(!new Compiler("stdlib", null, null, new StoredQueries("another configuration", [whole])).storeLoaded,
			"a store of another identity loads");
	}

	/** A stage can reject functions by opcode without materializing any of the stored bodies. */
	static function checkOpcodeHeaders(first:Compiler, whole:haxe.io.Bytes, names:Array<String>):Void {
		var stored = storedFunctions(loaded([whole]), names), checked = 0;
		for (name => fn in stored) {
			if (fn.bodyDecoded())
				continue;
			var original = first.state.irGeneration.kept(IrSymbol.of(name).id);
			if (original == null)
				throw 'missing original IR for $name';
			for (opcode in 0...IrOpcode.COUNT)
				if (fn.mayContain(opcode) != original.mayContain(opcode))
					throw 'stored opcode summary differs for $name at opcode $opcode';
			expect(!fn.bodyDecoded(), 'querying opcodes decoded $name');
			checked++;
		}
		expect(checked > 0, "the store holds undecoded bodies to query");
	}

	static function compiler(sources:Map<String, String>):Compiler {
		var result = new Compiler("stdlib");
		update(result, sources);
		return result;
	}

	static function update(target:Compiler, sources:Map<String, String>):Void
		for (path => text in sources)
			target.update(path, text);

	/** A fresh compiler with the store `segments` loaded, before it is given any source. */
	static function loaded(segments:Array<haxe.io.Bytes>):Compiler {
		var result = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments));
		expect(result.storeLoaded, "the store loads");
		return result;
	}

	/** Of `names`, the functions whose IR the store loaded into `target`, by name. */
	static function storedFunctions(target:Compiler, names:Array<String>):Map<String, IrFunction> {
		var result:Map<String, IrFunction> = [];
		for (name in names) {
			var fn = target.state.irGeneration.kept(IrSymbol.of(name).id);
			if (fn != null)
				result.set(name, fn);
		}
		return result;
	}

	static function run(result:compiler.Compiler.CompileResult):Int
		return new IrInterpreter(result.ir).run("Main.main");

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
