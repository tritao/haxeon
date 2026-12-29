package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.passes.enums.IrEnumTagLowering.IrTagEscapeReader;
import compiler.ir.passes.enums.IrEnumTagLowering.IrTagEscapesPass;
import compiler.ir.passes.objects.IrDevirtualization;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import std.process.Environment;

/**
 * Fused pre-inliner per-function stage combining:
 * 1. `IrTagEscapesPass` (late enum-tag escape adapters after retained assembly adapters), and
 * 2. `IrDevirtualization` (closed-world monomorphic/exact/concrete-interface call devirtualization, in a release build).
 *
 * Neither pass summarizes functions, and `IrTagEscapesPass` preserves all function signatures while only appending
 * enum-tag adapter functions in `finish`, so `IrDevirtualization` sees the exact post-escape bodies and signatures
 * without a second `IrStageMemos` stage boundary or double thaw.
 */
class IrPreInlineFinalize extends IrTagEscapesPass {
	public static inline final STAGE = "pre-inline-finalize";

	static inline final DEVIRT_FACT_BASE = IrTagEscapeReader.FIRST_OWN;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var devirt:Null<IrDevirtualization> = null;
		if (context.isRelease()) {
			var stats = Environment.variable("HAXEON_IR_DEVIRT_STATS");
			var statsEnabled = stats != null && !stats.isEmpty() && stats != "0";
			devirt = new IrDevirtualization(IrProgramIndex.of(program), context.passScratch, context.stageMemos,
				context.stageMemos == null, statsEnabled, program);
		}
		return new IrPreInlineFinalize(program, context.passScratch, context.stageMemos, devirt);
	}

	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final devirt:Null<IrDevirtualization>;

	public function new(program:IrProgram, scratch:IrPassScratch, memos:Null<IrStageMemos>,
			devirt:Null<IrDevirtualization>) {
		super(program, scratch.bodyBuilder, memos, STAGE);
		this.scratch = scratch;
		this.memos = memos;
		this.devirt = devirt;
	}

	override public function parallelMemoized():Bool {
		var d = devirt;
		return d == null || d.parallelMemoized();
	}

	override public function readsFactValues():Bool
		return false;

	override public function parallel():Bool {
		var d = devirt;
		return memos == null && (d == null || d.parallel());
	}

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return true;

	override public function usesParallelIndex():Bool
		return true;

	override public function makesRequests():Bool
		return true;

	override public function appendsOnly():Bool
		return true;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		super.prepare(functions, summaries, names);
		var d = devirt;
		if (d != null)
			d.prepare(functions, summaries, names);
	}

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		super.prepareRun(functions, summaries, names, run);
		var d = devirt;
		if (d != null)
			d.prepareRun(functions, summaries, names, run);
	}

	override public function prepareParallel():Void {
		super.prepareParallel();
		var d = devirt;
		if (d != null)
			d.prepareParallel();
	}

	override public function factObjects():Null<compiler.ir.IrObjectTable> {
		var d = devirt;
		return d == null ? null : d.factObjects();
	}

	override public function readsObjectsAlone(kind:Int):Bool {
		var d = devirt;
		return d != null && kind >= DEVIRT_FACT_BASE && d.readsObjectsAlone(kind - DEVIRT_FACT_BASE);
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind < DEVIRT_FACT_BASE)
			return super.fact(kind, key);
		var d = devirt;
		return d == null ? 0 : d.fact(kind - DEVIRT_FACT_BASE, key);
	}

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameT = stage.sameTables(program);
		var sameF = stage.sameFlag(devirt != null);
		return !signaturesChanged && sameT && sameF;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody();
		var currentBody = source;
		var edited:Null<IrBody> = null;
		var mutated = false;

		// 1. Late enum-tag escapes.
		var bodyBuilder = (parallel()
			|| reader.isRecording()) ? compiler.ir.IrBodyBuilder.worker() : scratch.bodyBuilder;
		var escaped = rewriteEscapesBody(source, bodyBuilder, reader);
		if (escaped != null) {
			edited = escaped;
			currentBody = escaped;
			mutated = true;
		}

		// 2. Closed-world devirtualization (reuses the same thawed body if late tag escapes edited it).
		var d = devirt;
		if (d != null && IrDevirtualization.mayHaveBodyCandidates(currentBody)) {
			var s = parallel() || reader.isRecording() ? IrPassScratch.worker() : scratch;
			var devirted = d.transformBody(currentBody, edited, s, reader, DEVIRT_FACT_BASE);
			if (devirted != null) {
				edited = devirted;
				currentBody = devirted;
				mutated = true;
			}
		}

		if (!mutated || edited == null)
			return fn;
		return IrFunction.ofOwnedBody(edited, fn);
	}

	override public function finishAppended(functions:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		var added = super.finishAppended(functions, run);
		var d = devirt;
		if (d != null)
			d.finish([]);
		return added;
	}
}
