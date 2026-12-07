import compiler.Compiler;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.tools.IrInterpreter;
import compiler.query.QueryStore.StoredQueries;

/**
 * A compile server's restart from its query store (ADR 0025, the step 3 plan's slices 3.1 and 3.3): a fresh compiler that loads
 * the store and builds the same sources gets back the stored IR of every typed function, as the very objects loaded, and the IR
 * stages take their stored memos; an edited function is made again, and the store's later segments refer to the functions
 * earlier ones hold.
 */
class IrStoreRestartMain {
	static inline final IDENTITY = "restart test";

	static final SOURCES = [
		"Point.hx"
			=> "class Point { public var x:Int; public var y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } "
			+ "public function sum():Int return x + y; }",
		"Shapes.hx" => "class Shapes { public static function total(points:Array<Point>):Int { var result = 0; "
			+ "for (point in points) result += point.sum(); return result; } "
			+ "public static function scaled(points:Array<Point>, by:Int):Array<Point> return points.map(p -> new Point(p.x * by, p.y)); }",
		"Main.hx" => "function main():Int { var points = [new Point(1, 2), new Point(3, 4)]; "
			+ "var labels = [for (p in points) {name: p.x * 10, value: p.sum()}]; "
			+ "return Shapes.total(Shapes.scaled(points, 2)) + labels.length; }"
	];

	static final EDITED_MAIN = "function main():Int { var points = [new Point(1, 2), new Point(3, 4)]; "
		+ "var labels = [for (p in points) {name: p.x * 10, value: p.sum()}]; "
		+ "return Shapes.total(Shapes.scaled(points, 3)) + labels.length; }";

	static function main():Void {
		var first = compiler(SOURCES);
		var built = first.compile("Main");
		expect(run(built) == 16, "the first build runs");
		var names = [for (fn in built.ir.functions) fn.name];
		var whole = first.state.queries.save(IDENTITY, true);

		// The same sources after a restart: every function the store holds comes back as the object loaded.
		var restarted = loaded([whole]);
		var stored = storedFunctions(restarted, names);
		expect(Lambda.count(stored) > 0, "the store holds the typed functions' IR");
		update(restarted, SOURCES);
		var rebuilt = restarted.compile("Main");
		expect(run(rebuilt) == 16, "the restarted build runs");
		// The stages' memos were made from the stored functions, so the restarted build takes them: it makes only what every build
		// makes afresh (the entry point).
		var firstRewrites = built.metrics.stageRewrites, restartRewrites = rebuilt.metrics.stageRewrites;
		expect(restartRewrites * 10 < firstRewrites,
			'the restarted build made $restartRewrites functions in the IR stages, of $firstRewrites in the first build');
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
		expect(run(edited.compile("Main")) == 20, "the edited build after a restart runs the edit");
		var remade = [];
		for (name => fn in before)
			if (edited.state.irGeneration.kept(IrSymbol.of(name).id) != fn)
				remade.push(name);
		expect(remade.length > 0 && remade.indexOf("main") >= 0, 'the edited main was made again, remade: $remade');
		expect(remade.length < Lambda.count(before), 'only what the edit changed was made again, remade: $remade');

		// A segment after the whole store: the session builds the edit and writes what changed, which refers to the functions the
		// first segment holds; loading both gives the edited build its functions back.
		first.update("Main.hx", EDITED_MAIN);
		var editedNames = [for (fn in first.compile("Main").ir.functions) fn.name];
		var segment = first.state.queries.save(IDENTITY, false);
		expect(segment.length < whole.length, "a segment holds what changed, not everything");
		var twice = loaded([whole, segment]);
		var both = storedFunctions(twice, editedNames);
		update(twice, sources);
		expect(run(twice.compile("Main")) == 20, "the build from two segments runs");
		for (name => fn in both)
			expect(twice.state.irGeneration.kept(IrSymbol.of(name).id) == fn,
				'the build from two segments made $name again');

		// A store of another identity is not loaded.
		expect(!new Compiler("stdlib", null, null, new StoredQueries("another configuration", [whole])).storeLoaded,
			"a store of another identity loads");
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
		return new IrInterpreter(result.ir).run("main");

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw message;
}
