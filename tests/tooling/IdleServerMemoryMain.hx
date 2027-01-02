import compiler.compilation.ProcessMemory;
import compiler.core.Parallel;
import std.Exception;
import std.bytes.Bytes;
import std.memory.Collector;

/**
 * An idle compile server gives back what its pause's own work left (`ProcessMemory.whileIdle`). Writing the query store runs on the
 * worker pool, whose parked threads keep their last job in their stack frames, which a collection scans: unless the pool is stopped,
 * the job's data, every IR body of the program decoded, stays for as long as the server waits.
 */
class IdleServerMemoryMain {
	static inline final BLOCKS = 128;
	static inline final BLOCK_BYTES = 1024 * 1024;

	static function main():Void {
		ProcessMemory.compileServer();
		// A server's first build collects less often, and the collection after it restores the server's trigger floor.
		var floor = Collector.minimumTriggerBytes();
		ProcessMemory.beforeFirstBuild();
		if (Collector.minimumTriggerBytes() <= floor)
			throw new Exception("the first build kept the server's trigger floor");
		ProcessMemory.betweenRequests();
		if (Collector.minimumTriggerBytes() != floor)
			throw new Exception("the first build's trigger floor outlived its request");

		var before = Collector.heapBytes();
		var sum = work();
		if (sum != BLOCKS)
			throw new Exception('the pool ran $sum of $BLOCKS pieces');
		if (scrubStack(16) != 16)
			throw new Exception("stack scrub did not complete");
		var during = (Collector.heapBytes() - before).toFloat();
		if (during < BLOCKS * BLOCK_BYTES / 2)
			throw new Exception('the job held only $during bytes, too few to tell');
		ProcessMemory.whileIdle();
		if (Parallel.hasWorkers())
			throw new Exception("idle compile server retained worker threads");
		var kept = (Collector.heapBytes() - before).toFloat();
		if (kept > BLOCKS * BLOCK_BYTES / 4)
			throw new Exception('an idle server keeps ${Math.round(kept / BLOCK_BYTES)} MB of a finished ${BLOCKS} MB job');

		// The next request recreates the pool. Its workers must also be gone before the idle timer fires.
		Parallel.forEach(BLOCKS, 4, _ -> {});
		if (!Parallel.hasWorkers())
			throw new Exception("compile server did not restart its worker pool");
		ProcessMemory.betweenRequests();
		if (Parallel.hasWorkers())
			throw new Exception("compile server retained worker threads between requests");

		// An idle language server compacts sparse pages, releases workers, and switches to concurrent marking.
		ProcessMemory.languageServer();
		var lspBefore = Collector.heapBytes();
		var lspSum = work();
		if (lspSum != BLOCKS)
			throw new Exception('the LSP pool ran $lspSum of $BLOCKS pieces');
		if (scrubStack(16) != 16)
			throw new Exception("stack scrub did not complete");
		if (!ProcessMemory.editorHasGarbage())
			throw new Exception("language server did not record garbage before idle compaction");
		ProcessMemory.whileEditorIdle();
		if (ProcessMemory.editorHasGarbage())
			throw new Exception("whileEditorIdle left editorHasGarbage set");
		var lspKept = (Collector.heapBytes() - lspBefore).toFloat();
		if (lspKept > BLOCKS * BLOCK_BYTES / 4)
			throw new Exception('an idle language server keeps ${Math.round(lspKept / BLOCK_BYTES)} MB of a finished ${BLOCKS} MB job');
		println("idle server memory: OK");
	}

	/** Overwrites dead slots left on the main thread's stack by `work()` without touching worker threads. */
	@:noInline static function scrubStack(depth:Int):Int {
		var a = 0, b = 0, c = 0, d = 0, e = 0, f = 0, g = 0, h = 0;
		var keep = a + b + c + d + e + f + g + h;
		return depth <= 0 ? keep : 1 + scrubStack(depth - 1);
	}

	/** A job of the pool over blocks only it holds, as the store's writer runs one over the bodies it decoded. */
	@:noInline static function work():Int {
		var blocks = [for (_ in 0...BLOCKS) Bytes.alloc(BLOCK_BYTES)], done = [for (_ in 0...BLOCKS) 0];
		Parallel.forEachWith(BLOCKS, 4, () -> blocks, (index, held) -> {
			for (at in 0...4096)
				held[index].set(at, 1);
			done[index] = held[index].get(0);
		});
		var sum = 0;
		for (value in done)
			sum += value;
		return sum;
	}
}
