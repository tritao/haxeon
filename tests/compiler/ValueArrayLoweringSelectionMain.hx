import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.ir.passes.arrays.IrValueArrayVisits;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.IrStage;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * Adding element shapes must not multiply the work for bodies with no array operations: a shape's rewrite visits only the
 * functions whose types name arrays of it (`ValueArrayFunctionIndex.select`), not every function to learn it is not selected. And
 * arrays a function only names in its signature, of `Dynamic` or of reference objects, are no dynamic views: they must not make
 * the rewrite copy its body for the Dynamic-view rewrite. Both are counted (`IrValueArrayVisits`), not measured in bytes.
 */
class ValueArrayLoweringSelectionMain {
	/** Unrelated functions (no array operation) added to the program; above `ValueArrayFunctionIndex.prepopulate`'s threshold. */
	static inline final FUNCTIONS = 128;

	static function main():Void {
		selectionKeepsTheProgram();
		var unrelatedVisits = transformed(8, FUNCTIONS) - transformed(8,
			0) - (transformed(1, FUNCTIONS) - transformed(1, 0));
		if (unrelatedVisits != 0)
			throw 'Seven more element shapes transformed $unrelatedVisits more unrelated functions in a session';
		var report = [];
		for (shapes in [1, 8])
			for (unusedArrayMetadata in [false, true]) {
				var without = visits(shapes, 0, unusedArrayMetadata),
					among = visits(shapes, FUNCTIONS, unusedArrayMetadata),
					label = '$shapes element shape(s)${unusedArrayMetadata ? " and unused array signatures" : ""}';
				// The two functions with array operations: one reading an array of Record0, one with a dynamic view.
				if (without.copied != 2 || without.dynamicViews != 1)
					throw 'The value array rewrite of $label copied ${without.copied} functions, ${without.dynamicViews} for dynamic views, not the two with array operations';
				if (among.dynamicViews != without.dynamicViews)
					throw 'Unused array signatures triggered a Dynamic-view rewrite: $label copied ${among.dynamicViews} functions for dynamic views with $FUNCTIONS unrelated functions, ${without.dynamicViews} without';
				if (among.selected != without.selected || among.copied != without.copied)
					throw 'The value array rewrite of $label visited unrelated functions: selected ${among.selected} and copied ${among.copied} with $FUNCTIONS of them, ${without.selected} and ${without.copied} without';
				report.push('$label: ${among.selected} selected, ${among.copied} copied');
			}
		println('PASS: unrelated functions stay unvisited across element shapes and unused array signatures (${report.join("; ")})');
	}

	/**
	 * How many functions the session's stages transformed rather than took from a memo (`IrStageMemos.rewrites`) in a first build of
	 * the program with `shapes` element shapes and `functions` unrelated functions: every function a stage visits in a new session.
	 */
	static function transformed(shapes:Int, functions:Int):Int {
		var memos = session(), program = build(shapes, functions, false);
		memos.startBuild(program.functions, false);
		memos.database.newRevision(false);
		IrValueArrayProgramRewrite.rewriteAll(program, 64, HashLink, new IrPassScratch(), memos);
		return memos.rewrites;
	}

	static function session():IrStageMemos {
		var database = new QueryDatabase();
		return new IrStageMemos(database,
			database.register(new ComputedQueryKind<IrFunction>("ir-generation",
			compiler.ir.codec.IrFunctionStateEquality.same)),
			database.registerTable(new compiler.ir.codec.IrFunctionTable()),
			compiler.ir.pipeline.IrPipeline.memoDeclarations());
	}

	/**
	 * In a stage list the program's functions may be the session's run buffer the stage before wrote (`IrStageMemos.runChain`). A
	 * shape's rewrite runs its stage on its selection of them, which changes a function: that run must not write the buffer the
	 * program holds. It did, and left the program with the selection's length, so putting the rewritten function back at its
	 * position failed (the frozen self-compile's first session build).
	 */
	static function selectionKeepsTheProgram():Void {
		var memos = session(),
			program = build(1, 64, false),
			user = new IrBuilder(),
			values = user.argument("values", Array(Obj(SymbolTable.intern("Record0"))));
		user.returnValue(user.fieldGet(user.arrayGet(values, user.constInt(0), Obj(SymbolTable.intern("Record0"))), "x",
			I32));
		var original = user.finish("user", I32, Ordinary);
		program.functions.push(original);
		var count = program.functions.length,
			context = new IrPipelineContext(compiler.ir.pipeline.TargetProfile.hashLink, HashLink);
		context.stageMemos = memos;
		// The first stage runs as one of the pipeline's, whose memos a session declares.
		var before = compiler.ir.pipeline.IrPipeline.target.stages.find(stage -> stage.memoizes);
		if (before == null)
			throw "The target pipeline has no memoized stage";
		var list = new IrStageList("selection", [IrFunctionStages.programStage(before.name, (_, _) -> new TouchMain()),
			new IrStage("value-arrays", (program, context) -> {
				IrValueArrayProgramRewrite.rewriteAll(program, 64, HashLink, context.passScratch, context.stageMemos);
				program;
			})]);
		memos.startBuild(program.functions, false);
		memos.database.newRevision(false);
		program = list.run(program, context);
		if (program.functions.length < count)
			throw 'The value array rewrite left ${program.functions.length} of the program\'s $count functions';
		if (program.functions.find(fn -> fn.name == "user") == original)
			throw 'The value array rewrite did not change the function reading an array of Record0';
		compiler.ir.IrVerifier.verify(program);
	}

	/**
	 * What a cold rewrite of the program with `shapes` element shapes and `functions` unrelated functions visited, besides the two
	 * functions with array operations (`build`).
	 */
	static function visits(shapes:Int, functions:Int, unusedArrayMetadata:Bool):IrValueArrayVisits {
		var program = build(shapes, functions, unusedArrayMetadata, true), visits = new IrValueArrayVisits();
		IrValueArrayProgramRewrite.rewriteAll(program, 64, HashLink, null, null, null, visits);
		compiler.ir.IrVerifier.verify(program);
		return visits;
	}

	/**
	 * A program with `shapes` value objects, a static array of each, and `functions` unrelated functions, which have no array
	 * operation; with `unusedArrayMetadata` each also takes an `Array<Dynamic>` and an array of a reference object it never reads.
	 * With `arrayOperations` it has a function reading an array of Record0 and one reading an `Array<Dynamic>` (a dynamic view).
	 */
	static function build(shapes:Int, functions:Int, unusedArrayMetadata:Bool, arrayOperations:Bool = false):IrProgram {
		var program = new IrProgram("main"), entry = new IrBuilder();
		entry.returnValue(entry.constInt(42));
		program.functions.push(entry.finish("main", I32, Ordinary));
		if (arrayOperations) {
			var reader = new IrBuilder(), values = reader.argument("values", Array(Obj(SymbolTable.intern("Record0"))));
			reader.returnValue(reader.fieldGet(reader.arrayGet(values, reader.constInt(0),
				Obj(SymbolTable.intern("Record0"))),
				"x", I32));
			program.functions.push(reader.finish("readsRecords", I32, Ordinary));
			var view = new IrBuilder(), items = view.argument("items", Array(Dyn));
			view.returnValue(view.arrayGet(items, view.constInt(0), Dyn));
			program.functions.push(view.finish("readsDynamic", Dyn, Ordinary));
		}
		for (i in 0...shapes) {
			var name = "Record" + i;
			program.objects.push({
				name: name,
				isValue: true,
				base: null,
				interfaces: [],
				methods: [],
				fields: [{name: "x", type: I32}]
			});
			program.staticFields.push({name: "values" + i, type: Array(Obj(SymbolTable.intern(name)))});
		}
		program.objects.push({name: "Ordinary", isValue: false, base: null, interfaces: [], methods: [], fields: []});
		for (i in 0...functions) {
			var b = new IrBuilder(), result = b.constInt(i);
			if (unusedArrayMetadata) {
				b.argument("unusedDynamic", Array(Dyn));
				b.argument("unusedReference", Array(Obj(SymbolTable.intern("Ordinary"))));
			}
			for (j in 0...20)
				result = b.add(result, b.constInt(j));
			b.returnValue(result);
			program.functions.push(b.finish("unrelated" + i, I32, Ordinary));
		}
		return program;
	}
}

/** Rewrites `main` into a copy of itself, so a run in a session writes its output to a buffer (`IrStageMemos.runChain`). */
private class TouchMain extends IrFunctionPass {
	public function new() {}

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return false;

	override public function makesRequests():Bool
		return false;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction
		return fn.name == "main"
			? IrFunction.ofOwnedBody(IrBodyEdit.acquireBody(fn.encodedBody(), new compiler.ir.IrBodyBuilder())) : fn;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
