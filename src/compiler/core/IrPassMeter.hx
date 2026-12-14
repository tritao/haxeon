package compiler.core;

/** One IR pass's time and allocation in one compile. */
typedef IrPassCost = {
	final name:String;
	final milliseconds:Float;
	final bytes:Float;
	final count:Float;

	/** Functions whose blocks or body the pass read (`IrFunction.census`). */
	final read:Int;

	/** Functions the pass made: a new object for one it changed, or one it added. */
	final made:Int;

	/** Functions of its input the pass did not hand on: replaced by one it made, or removed. */
	final dropped:Int;
}

/** Where a pass started: the time and the allocation counters. */
typedef IrPassStart = {
	final time:Float;
	final allocation:AllocationMeter.AllocationSnapshot;
}

/**
 * Time and allocation of each IR pass in one compile, in the order the passes first ran, for the driver's timings line. A pass that runs more
 * than once (value phi scalarization runs between other passes) is summed under one name. A pass costs two meter samples: `start` and
 * `stop`, called by the stages `compiler.ir.pipeline.IrPipeline` meters. A compile that prints the pass reports has one for its pipeline
(`IrPipelineContext.meter`, `Compiler.meterPasses`); any other meters nothing.
 */
@:nullSafety(Strict)
class IrPassMeter {
	final order:Array<String> = [];
	final milliseconds:Map<String, Float> = [];
	final bytes:Map<String, Float> = [];
	final counts:Map<String, Float> = [];
	final reads:Map<String, Int> = [];
	final made:Map<String, Int> = [];
	final dropped:Map<String, Int> = [];

	public function new() {}

	/** The sample `stop` measures from. */
	public function start():IrPassStart
		return {time: haxe.Timer.stamp(), allocation: AllocationMeter.sample()};

	/** Records the time taken and what was allocated since `before` under `name`. */
	public function stop(name:String, before:IrPassStart):Void {
		record(name, before, AllocationMeter.sample(), haxe.Timer.stamp());
	}

	function record(name:String, before:IrPassStart, after:AllocationMeter.AllocationSnapshot, time:Float):Void {
		if (!bytes.exists(name))
			order.push(name);
		var prevMilliseconds = milliseconds.get(name);
		var prevBytes = bytes.get(name);
		var prevCounts = counts.get(name);
		milliseconds.set(name,
			(prevMilliseconds == null ? 0.0 : prevMilliseconds) + (time - before.time) * 1000);
		bytes.set(name, (prevBytes == null ? 0.0 : prevBytes) + after.bytes - before.allocation.bytes);
		counts.set(name, (prevCounts == null ? 0.0 : prevCounts) + after.count - before.allocation.count);
	}

	/** Records, under `name`, how many functions a pass read, made and dropped (`compiler.ir.pipeline.IrStage.IrStageHooks.census`). */
	public function functions(name:String, read:Int, madeCount:Int, droppedCount:Int):Void {
		var prevReads = reads.get(name);
		var prevMade = made.get(name);
		var prevDropped = dropped.get(name);
		reads.set(name, (prevReads == null ? 0 : prevReads) + read);
		made.set(name, (prevMade == null ? 0 : prevMade) + madeCount);
		dropped.set(name, (prevDropped == null ? 0 : prevDropped) + droppedCount);
	}

	/** One entry per pass: name, milliseconds, bytes, objects. */
	public function entries():Array<IrPassCost> {
		var result:Array<IrPassCost> = [];
		for (name in order) {
			var passBytes = bytes.get(name),
				passCount = counts.get(name),
				passTime = milliseconds.get(name),
				passReads = reads.get(name),
				passMade = made.get(name),
				passDropped = dropped.get(name);
			result.push({
				name: name,
				milliseconds: passTime == null ? 0.0 : passTime,
				bytes: passBytes == null ? 0.0 : passBytes,
				count: passCount == null ? 0.0 : passCount,
				read: passReads == null ? 0 : passReads,
				made: passMade == null ? 0 : passMade,
				dropped: passDropped == null ? 0 : passDropped
			});
		}
		return result;
	}
}
