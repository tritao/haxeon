import compiler.core.AllocationMeter;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite;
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
		var database = new QueryDatabase(),
			memos = new IrStageMemos(database,
				database.register(new ComputedQueryKind<IrFunction>("ir-generation",
				compiler.ir.codec.IrFunctionStateEquality.same)),
				database.registerTable(new compiler.ir.codec.IrFunctionTable()),
				compiler.ir.pipeline.IrPipeline.memoDeclarations()),
			program = build(shapes, functions, false);
		memos.startBuild(program.functions, false);
		database.newRevision(false);
		IrValueArrayProgramRewrite.rewriteAll(program, 64, HashLink, new IrPassScratch(), memos);
		return memos.rewrites;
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
			program.staticFields.push({name: "values" + i, type: Array(Obj(name))});
		}
		program.objects.push({name: "Ordinary", isValue: false, base: null, interfaces: [], methods: [], fields: []});
		for (i in 0...functions) {
			var b = new IrBuilder(), result = b.constInt(i);
			if (unusedArrayMetadata) {
				b.argument("unusedDynamic", Array(Dyn));
				b.argument("unusedReference", Array(Obj("Ordinary")));
			}
			for (j in 0...20)
				result = b.add(result, b.constInt(j));
			b.returnValue(result);
			program.functions.push(b.finish("unrelated" + i, I32, Ordinary));
		}
		return program;
	}
}
