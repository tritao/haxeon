import compiler.core.AllocationMeter;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.pipeline.IrStage;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * Adding element shapes must not multiply the work or the allocation for bodies with no array operations: a shape's rewrite
 * visits only the functions whose types name arrays of it (`ValueArrayFunctionIndex.select`), not every function to learn it is
 * not selected.
 */
class ValueArrayLoweringSelectionMain {
	/**
	 * Bytes one more element shape may cost per unrelated function (one with no array operation): none, since a shape's pass never
	 * visits it. The bound only allows for the counter's granularity; visiting every function per shape cost about 95 bytes.
	 */
	static inline final MAX_BYTES_PER_FUNCTION_PER_SHAPE = 8.0;

	/**
	 * Enough unrelated functions that each measurement is far above the counter's granularity: with allocation buffers
	 * hl.Gc.totalAllocated() counts a thread's reserved run of blocks (about 4 KB), not each object, and at 128 functions
	 * one run moved the metadata ratio across its 1.25 bound (61016 against 65112 plain bytes, 78752 both times).
	 */
	static inline final FUNCTIONS = 512;

	static function main():Void {
		selectionKeepsTheProgram();
		var unrelatedVisits = transformed(8, FUNCTIONS) - transformed(8,
			0) - (transformed(1, FUNCTIONS) - transformed(1, 0));
		if (unrelatedVisits != 0)
			throw 'Seven more element shapes transformed $unrelatedVisits more unrelated functions in a session';
		// The first rewrite fills process-wide tables (type ids) the later ones read.
		overhead(8);
		var one = overhead(1), eight = overhead(8);
		// The ratio alone passed while a per-shape cost sat behind a constant part (the operand arrays of the bodies): the slope is the measure.
		var slope = (eight - one) / 7 / FUNCTIONS;
		if (one <= 0 || eight > one * 3)
			throw 'Unrelated bodies were rebuilt per element shape: one=$one eight=$eight';
		if (slope > MAX_BYTES_PER_FUNCTION_PER_SHAPE)
			throw 'An element shape costs $slope bytes per unrelated function, above ${MAX_BYTES_PER_FUNCTION_PER_SHAPE}: one=$one eight=$eight';
		var metadataOnly = overhead(1, true);
		if (metadataOnly > one * 1.25)
			throw 'Unused array signatures triggered a Dynamic-view rewrite: plain=$one metadata=$metadataOnly';
		Sys.println('PASS: unrelated body allocation stays bounded across element shapes ($one / $eight bytes, ${Math.round(slope)} bytes per function per shape; unused array metadata $metadataOnly bytes)');
	}

	static function overhead(shapes:Int, unusedArrayMetadata:Bool = false):Float
		return measure(shapes, FUNCTIONS, unusedArrayMetadata) - measure(shapes, 0, unusedArrayMetadata);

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
		var before = Lambda.find(compiler.ir.pipeline.IrPipeline.target.stages, stage -> stage.memoizes);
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
		if (Lambda.find(program.functions, fn -> fn.name == "user") == original)
			throw 'The value array rewrite did not change the function reading an array of Record0';
		compiler.ir.IrVerifier.verify(program);
	}

	static function measure(shapes:Int, functions:Int, unusedArrayMetadata:Bool):Float {
		var program = build(shapes, functions, unusedArrayMetadata);
		var before = AllocationMeter.sample();
		IrValueArrayProgramRewrite.rewriteAll(program, 64, HashLink);
		var bytes = AllocationMeter.sample().bytes - before.bytes;
		compiler.ir.IrVerifier.verify(program);
		return bytes;
	}

	static function build(shapes:Int, functions:Int, unusedArrayMetadata:Bool):IrProgram {
		var program = new IrProgram("main"), entry = new IrBuilder();
		entry.returnValue(entry.constInt(42));
		program.functions.push(entry.finish("main", I32, Ordinary));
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
			? IrFunction.ofOwnedBody(fn.encodedBody().forEditing(new compiler.ir.IrBodyBuilder())) : fn;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
