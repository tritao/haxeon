import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrTypeIds;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrEdges.IrEdgeKind;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.passes.cleanup.IrWholeProgramNullFold;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/** The post-inline folds and prunes of a session: what they reuse from last build, and what makes them decide again. */
class WholeProgramNullFoldMain {
	static function session():{database:QueryDatabase, memos:IrStageMemos} {
		var database = new QueryDatabase();
		return {
			database: database,
			memos: new IrStageMemos(database,
				database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)),
				database.registerTable(new compiler.ir.codec.IrFunctionTable()),
				compiler.ir.pipeline.IrPipeline.memoDeclarations())
		};
	}

	static function finish(b:IrBuilder, name:String, result:IrType):IrFunction {
		var fn = b.finish(name, result, Ordinary);
		fn.encodedBody().freeze(false);
		return fn;
	}

	/** Stores a value to `hook` when it `writes`, and calls `calls`. */
	static function installer(name:String, writes:Bool, ?calls:String):IrFunction {
		var b = new IrBuilder();
		if (calls != null)
			b.call(calls, [], Void);
		if (writes)
			b.globalSet("hook", b.constString("installed"));
		b.returnVoid();
		return finish(b, name, Void);
	}

	static function expect(ok:Bool, message:String):Void
		if (!ok)
			throw message;

	static function reads(program:IrProgram, name:String):Bool {
		for (fn in program.functions)
			if (fn.name == name)
				return fn.encodedBody().mayContain(IrOpcode.GlobalGet)
					&& [for (row in fn.encodedBody().rows()) if (fn.encodedBody().opcode(row) == IrOpcode.GlobalGet)
					row].length > 0;
		throw 'no $name';
	}

	static function checkEdges():Void {
		var b = new IrBuilder();
		var receiver = b.argument("receiver", Obj(SymbolTable.intern("Owner")));
		b.call("before", [], I32);
		b.methodCall(receiver, "handle", [], I32);
		b.returnValue(b.call("after", [], I32));
		var fn = b.finish("caller", I32, Ordinary);
		var module = IrEdges.ofModule(fn), dispatch = IrEdges.ofDispatch(fn.encodedBody());
		if (!module.gives(IrEdges.edge(Value, IrTypeIds.id(I32))))
			throw "a module's walk must see the types of values";
		var kinds = [for (index in 0...dispatch.length) IrEdges.kindOf(dispatch.at(index))];
		if (kinds.length != 3 || kinds[0] != Call || kinds[1] != ClassSite || kinds[2] != Call)
			throw "invalid dispatch edge sequence";
		if (IrEdges.siteType(dispatch.at(1)) != "Owner" || IrEdges.siteMethod(dispatch.at(1)) != "handle")
			throw "missing dispatch method between ordinary calls";
		// An iterator over structures reads through the element reader, which no call of the function names.
		var iterating = new IrBuilder(),
			iterator = iterating.iteratorNew(iterating.argument("items",
				Array(Structure(compiler.core.Symbol.SymbolTable.intern("Named")))));
		iterating.iteratorNext(iterator, Structure(compiler.core.Symbol.SymbolTable.intern("Named")));
		iterating.returnValue(iterating.constVoid());
		var reader = IrEdges.edge(Use, compiler.ir.IrSymbol.of("__array_get_any").id);
		if (!IrEdges.ofDispatch(iterating.finish("iterating", Void, Ordinary).encodedBody()).gives(reader))
			throw "an iterator over structures must use the element reader";
		if (!IrEdges.same(module, IrEdges.ofModule(fn)))
			throw "unstable full edge summary";
	}

	static function programOf(functions:Array<IrFunction>, statics:Array<String>):IrProgram {
		var program = new IrProgram("main");
		program.functions = functions;
		program.staticFields = [for (name in statics) {name: name, type: Dyn}];
		return program;
	}

	/** Folding the source changes the last write to the target, which needs another round. */
	static function checkCascade():Void {
		var b = new IrBuilder();
		b.globalSet("target", b.globalGet("source", Dyn));
		b.returnValue(b.globalGet("target", Dyn));
		var main = finish(b, "main", Dyn), kept = session();
		for (build in 0...3) {
			var program = programOf([main], ["source", "target"]);
			kept.database.newRevision(true);
			kept.memos.startBuild(program.functions, true);
			IrWholeProgramNullFold.run(program, null, new IrPassScratch(), build == 2 ? null : kept.memos);
			expect(!reads(program, "main"), "stopped before the newly null write reached its reader");
		}
	}

	static function checkSession(checks:Bool):Void {
		var b = new IrBuilder();
		b.returnValue(b.globalGet("hook", Dyn));
		var main = finish(b, "main", Dyn), kept = session(), last:Null<IrFunction> = null;

		/** Builds what is given and compares it with a build that keeps nothing; how many walks ran. */
		function build(functions:Array<IrFunction>, known:Bool, folds:Bool, label:String):Int {
			function walked():Int {
				var count = 0;
				for (walk in IrWholeProgramNullFold.WALKS)
					count += walk.of(kept.memos).walkCount;
				return count;
			}
			var program = programOf([main].concat(functions), known ? ["hook"] : []),
				fresh = programOf([main].concat(functions), known ? ["hook"] : []),
				before = walked();
			kept.database.newRevision(checks);
			kept.memos.startBuild(program.functions, checks);
			IrWholeProgramNullFold.run(program, ["install"], new IrPassScratch(), kept.memos);
			IrWholeProgramNullFold.run(fresh, ["install"], new IrPassScratch());
			expect(program.functions.length == fresh.functions.length, '$label: kept other functions');
			for (index in 0...fresh.functions.length)
				expect(IrFunctionStateEquality.same(program.functions[index], fresh.functions[index]),
					'$label: ${fresh.functions[index].name} differs');
			expect(reads(program, "main") != folds, '$label: wrong fold');
			last = program.functions[0];
			return walked() - before;
		}

		var silent = installer("install", false);
		build([silent], true, true, "first build");
		var folded = last;
		expect(build([silent], true, true, "no change") == 0 && last == folded, "an unchanged build folded again");
		expect(build([installer("install", false)], true, true, "same summary") == 0 && last == folded,
			"a body with the same summary made the program walked or folded again");
		build([installer("install", true)], true, false, "a write appears");
		build([silent], true, true, "the write is gone");
		build([silent], false, false, "the global is no static any more");
		build([silent], true, true, "the global is a static again");
		// The writer is in the program all along, and an edit of another function reaches it.
		var writer = installer("writer", true);
		build([silent, writer], true, true, "an unreached writer");
		build([installer("install", false, "writer"), writer], true, false, "the writer is called");
		build([silent, writer], true, true, "the writer is unreached again");
	}

	/**
	 * When an incremental edit adds or removes a reachable function (changing `program.functions.length` and shifting indices)
	 * while `IrNullFoldAnswers` stays the same, unchanged foldable functions reuse their previously folded `IrFunction` objects
	 * by symbol identity instead of re-folding the whole program; changing `answers` or a foldable function's own body still
	 * invalidates cleanly.
	 */
	static function checkSessionStructuralReuse(checks:Bool):Void {
		function reader(name:String, ?calls:String, ?callVoid:String):IrFunction {
			var b = new IrBuilder();
			if (calls != null)
				b.call(calls, [], Dyn);
			if (callVoid != null)
				b.call(callVoid, [], Void);
			b.returnValue(b.globalGet("hook", Dyn));
			return finish(b, name, Dyn);
		}
		function find(program:IrProgram, name:String):IrFunction {
			for (fn in program.functions)
				if (fn.name == name)
					return fn;
			throw 'missing $name';
		}
		var main = reader("main", "helper"),
			helper = reader("helper"),
			silent = installer("install", false),
			extra = installer("extra", false),
			writer = installer("writer", true),
			kept = session();

		function runBuild(functions:Array<IrFunction>, folds:Bool, label:String):IrProgram {
			var program = programOf(functions, ["hook"]),
				fresh = programOf(functions.copy(), ["hook"]);
			kept.database.newRevision(checks);
			kept.memos.startBuild(program.functions, checks);
			IrWholeProgramNullFold.run(program, ["install"], new IrPassScratch(), kept.memos);
			IrWholeProgramNullFold.run(fresh, ["install"], new IrPassScratch());
			expect(program.functions.length == fresh.functions.length, '$label: function count differs');
			for (index in 0...fresh.functions.length)
				expect(IrFunctionStateEquality.same(program.functions[index], fresh.functions[index]),
					'$label: ${fresh.functions[index].name} differs');
			expect(reads(program, "main") != folds, '$label: wrong fold for main');
			expect(reads(program, "helper") != folds, '$label: wrong fold for helper');
			return program;
		}

		// Build 1: baseline with [main, helper, install] (3 surviving functions).
		var base = runBuild([main, helper, silent], true, "structural baseline");
		var foldedMain = find(base, "main"), foldedHelper = find(base, "helper");

		// Build 2: +1 surviving function (`extra` inserted before `helper`, shifting `helper`'s index by +1) with unchanged answers.
		var plusOne = runBuild([main, extra, helper, installer("install", false, "extra")], true,
			"structural +1 function");
		expect(plusOne.functions.length == 4, "structural +1 function: expected 4 functions");
		expect(find(plusOne, "main") == foldedMain, "structural +1 function: main re-folded despite unchanged answers");
		expect(find(plusOne, "helper") == foldedHelper,
			"structural +1 function: shifted helper re-folded despite unchanged answers");

		// Build 3: -1 surviving function (back to 3, shifting `helper` back) with unchanged answers.
		var minusOne = runBuild([main, helper, silent], true, "structural -1 function");
		expect(minusOne.functions.length == 3, "structural -1 function: expected 3 functions");
		expect(find(minusOne, "main") == foldedMain, "structural -1 function: main re-folded on shrink");
		expect(find(minusOne, "helper") == foldedHelper, "structural -1 function: helper re-folded on shrink");

		// Build 4: +1 surviving function that modifies `helper`'s body while `main` stays unchanged.
		var helperEdited = reader("helper", null, "extra");
		var editedAndShifted = runBuild([main, extra, helperEdited, installer("install", false, "extra")], true,
			"structural +1 with edited helper");
		expect(find(editedAndShifted, "main") == foldedMain,
			"structural +1 with edited helper: unchanged main re-folded");
		expect(find(editedAndShifted, "helper") != foldedHelper,
			"structural +1 with edited helper: edited helper reused stale folded body");

		// Build 5: +1 surviving function that introduces a write to `hook` (answers change -> must invalidate).
		var invalidated = runBuild([main, extra, writer, helper, installer("install", false, "writer")], false,
			"structural +1 writer invalidates");
		expect(find(invalidated, "main") != foldedMain, "writer did not invalidate main");
		expect(find(invalidated, "helper") != foldedHelper, "writer did not invalidate helper");

		// Build 6: `pruneOnly` preserves `IrStageChanges` (via `diffOutputs`) across a structural +1 change.
		if (!checks) {
			var devKept = session(),
				changes = new compiler.ir.pipeline.IrFunctionStages.IrStageChanges();
			var dev1 = programOf([main, helper, silent], ["hook"]);
			devKept.database.newRevision(false);
			devKept.memos.startBuild(dev1.functions, false);
			IrWholeProgramNullFold.pruneOnly(dev1, ["install"], devKept.memos, changes);
			var dev2 = programOf([main, extra, helper, installer("install", false, "extra")], ["hook"]);
			devKept.database.newRevision(false);
			devKept.memos.startBuild(dev2.functions, false);
			IrWholeProgramNullFold.pruneOnly(dev2, ["install"], devKept.memos, changes);
			expect(changes.previous != 0 && changes.current != null && changes.previousPositions != null,
				"pruneOnly dropped structural IrStageChanges on +1 function change");
		}
	}

	static function main():Void {
		checkEdges();
		checkCascade();
		checkSession(false);
		checkSession(true);
		checkSessionStructuralReuse(false);
		checkSessionStructuralReuse(true);
		Sys.println("PASS: post-inline null folding tracks writer, declaration and reachability changes");
	}
}
