package compiler.compilation;

import compiler.core.Parallel;
import compiler.query.QueryStoreFiles;
import runtime.NumberText;
import std.io.Stdio;
import std.memory.Collector;
import std.memory.CollectorMode;
import std.memory.CollectorPolicy;
import std.process.Environment;

/**
 * The garbage collector's policy for a compiler process, chosen by what the process is.
 *
 * A one-shot compile is short and keeps a large live heap until it exits, so the runtime's default trigger re-marks that heap
 * many times. It collects at its phase boundaries (`PhaseCollections`) and within a phase once it has allocated a fraction of
 * what the last collection found alive, and never less than a floor, so a small program is collected little or not at all.
 * It sets no heap size to grow to first: a program of 80,000 lines then peaked a third higher, for no time saved.
 *
 * A compile server keeps its session live across requests, so its memory is that session plus what a request allocates. It
 * collects once after each compile's response, off the edit's path, and during a request only once it has allocated a fixed
 * fraction of what that collection found alive: a small edit then runs without a collection, and the peak stays a bounded
 * multiple of the session. A heap-sized trigger would instead grow with the garbage the heap keeps pages for. A request that
 * allocated a large part of the heap may leave the session scattered over sparse pages, so the collection after it also moves
 * the session together (`betweenRequests`) where the pages it empties give back enough to repay the second collection that
 * moves them: a small session's whole heap does not; a small edit leaves the pages as they were, and its collection moves
 * nothing.
 *
 * A compile server, once its first request is answered, keeps young collections on where the runtime takes them
 * (`CollectorPolicy.KeepYoung`): the collection after a small edit then marks what the edit allocated and not the whole
 * session, and a full one, with the world stopped, comes once what survived passes the trigger, after a large request, or
 * once idle. Elsewhere it marks concurrently, as a language server does once its initial workspace load settles: a full
 * collection pauses only twice and briefly while worker threads mark, for a write barrier while they do, so an edit never
 * waits on a whole mark of the session. During cold open, before the first compaction, a language server marks with the
 * world stopped (`CollectorPolicy.FullOnly`) so concurrent floating garbage and card tables do not inflate cold-open peak
 * memory; `whileEditorIdle` compacts sparse pages in bounded steps and then enables `CollectorPolicy.ConcurrentMark`. The
 * throughput profile, and so a one-shot compile, keeps marking with the world stopped, which costs it fewer instructions
 * (docs/design/COLLECTOR_PLAN.md). `HAXEON_GC_CONCURRENT_MARK` or `HL_GC_CONCURRENT_MARK` set either way wins in every
 * profile.
 *
 * `HAXEON_GC_PROFILE` (`throughput`, `server`, `interactive`, `low-memory`) and `HAXEON_GC_MIN_TRIGGER_MB`,
 * `HAXEON_GC_HEAP_TARGET_MB`, `HAXEON_GC_LIVE_RATIO`, `HAXEON_GC_TRIGGER_FRACTION`, `HAXEON_GC_EVAC`, `HAXEON_GC_EVAC_BUDGET`,
 * `HAXEON_GC_EVAC_SPARSITY` and `HAXEON_GC_CONCURRENT_MARK` override the default policy at startup.
 */
class ProcessMemory {
	static inline final MEGABYTE = 1024 * 1024;

	/**
	 * What a one-shot compile allocates at least before a collection starts within a phase; its phase ends collect whatever this
	 * is (`PhaseCollections`). A collection within a phase marks data the phase still holds and frees little: at 128 MB a cold
	 * build of 82,000 lines spent 5% more instructions, and the compiler's own build a quarter more time in pauses, for 60 MB
	 * less of peak.
	 */
	static inline final ONE_SHOT_MIN_TRIGGER_BYTES = 256 * MEGABYTE;

	static inline final ONE_SHOT_LIVE_RATIO = 0.5;
	static inline final IDLE_COPY_LIMIT_BYTES = 256 * MEGABYTE;
	static inline final SERVER_MIN_TRIGGER_BYTES = 64 * MEGABYTE;

	/**
	 * What a compile server's first build allocates at least before a collection starts in it (`beforeFirstBuild`). That build
	 * makes the whole session, all of which it keeps, so a collection within it marks what it built so far and frees little: at
	 * the server's usual floor a program of 80,000 lines spent a fifth more instructions in it, for 120 MB less of peak. It is
	 * the one-shot compile's floor: at twice that, the garbage of typing and of the IR passes lay on top of the session, some 40 MB
	 * more of peak in such a program, for no time saved.
	 */
	static inline final FIRST_BUILD_MIN_TRIGGER_BYTES = 256 * MEGABYTE;

	/**
	 * The part of a compile server's live session a request allocates before a collection starts in it. The mark runs beside the
	 * request, which allocates on until it ends, so the heap grows past this by what it allocates meanwhile: started late, a
	 * signature edit through a large program ends with all its garbage still held. Below this the peak hardly falls further, as
	 * the session's own size and that growth set it, and the marks repeat.
	 */
	static inline final COMPILE_SERVER_LIVE_RATIO = 0.4;

	/** The part of the heap a request allocates from which the collection after it may compact: a build of much of the program. */
	static inline final LARGE_REQUEST_HEAP_FRACTION = 0.125;

	/**
	 * What a server's compaction must give back, in bytes and as a part of the heap, for its pages to move: moving them is a
	 * second collection of the whole heap, with the process stopped.
	 */
	static inline final COMPACT_LEAST_FREED_BYTES = 32 * MEGABYTE;

	static inline final COMPACT_LEAST_FREED_FRACTION = 0.1;

	/** What a language server allocates before a pause in its messages is worth a collection: many small requests, or a large one. */
	static inline final EDITOR_GARBAGE_BYTES = 16 * MEGABYTE;

	/** What a language server's compaction must give back for its pages to move: its session is small, and so is the stop. */
	static inline final EDITOR_COMPACT_LEAST_FREED_BYTES = 4 * MEGABYTE;

	static inline final LSP_MIN_TRIGGER_BYTES:Int64 = 16 * MEGABYTE;
	static inline final LSP_LIVE_TRIGGER_RATIO = 0.30;
	static inline final LSP_TRIM_ALLOC_BYTES:Int64 = 24 * MEGABYTE;
	static inline final LSP_COMPACT_ALLOC_BYTES:Int64 = 256 * MEGABYTE;
	static inline final LSP_COMPACT_HEAP_GROWTH_BYTES:Int64 = 48 * MEGABYTE;
	static inline final LSP_COMPACT_COPY_LIMIT_BYTES:Int64 = 16 * MEGABYTE;
	static inline final LSP_COMPACT_MIN_FREED_BYTES:Int64 = 32 * MEGABYTE;
	static inline final LSP_COMPACT_MIN_FREED_FRACTION = 0.10;
	static inline final LSP_IDLE_COPY_LIMIT_BYTES:Int64 = 16 * MEGABYTE;
	static inline final LSP_IDLE_COMPACT_MAX_PASSES = 3;
	static inline final LSP_IDLE_COMPACT_CONTINUE_FREED_BYTES:Int64 = 12 * MEGABYTE;
	static inline final LSP_IDLE_COMPACT_MIN_FREED_FRACTION = 0.05;

	@:processWide("LSP allocation watermark for idle trims, which is the process's")
	static var lspLastTrimAllocated:Int64 = 0;

	@:processWide("LSP allocation watermark for idle compactions, which is the process's")
	static var lspLastCompactAllocated:Int64 = 0;

	@:processWide("LSP heap-bytes watermark for idle compactions, which is the process's")
	static var lspLastCompactHeap:Int64 = 0;

	@:processWide("allocation watermark for compile requests or editor compactions")
	static var allocatedAtRequestEnd:Int64 = 0;

	@:processWide("whether the trigger floor is the first build's, until the request's collection restores the server's")
	static var firstBuildTrigger = false;

	@:processWide("collector policy deferred until the first compile response or editor compaction")
	static var pendingPolicy:Null<CollectorPolicy> = null;

	/** Sets the policy of a process that compiles once and exits: called first, as only then may the phase ends compact. */
	public static function oneShotCompile():Void {
		Collector.allowMoving();
		applyProfile("throughput");
	}

	/**
	 * Sets the policy of a compile server, before its first request. That request builds the whole session and no edit waits on
	 * it, so it marks with the world stopped, as a one-shot compile does: marking beside it, the heap grew by what the request
	 * allocated during each mark. Concurrent marking starts once it is answered (`betweenRequests`). A collector setting the
	 * environment names applies from the start.
	 */
	public static function compileServer():Void {
		Collector.allowMoving();
		applyProfile("server");
	}

	/**
	 * Raises the trigger floor for a compile server's first build of a program, until the collection after it
	 * (`betweenRequests`): no edit waits on that build. A check is not one: the floor saved it nothing, and raised its peak by
	 * half. A trigger the environment sets, or a profile it names, stays as asked.
	 */
	public static function beforeFirstBuild():Void {
		if (Environment.variable("HAXEON_GC_PROFILE") != null
			|| Environment.variable("HAXEON_GC_MIN_TRIGGER_MB") != null
			|| Environment.variable("HL_GC_MIN_TRIGGER") != null)
			return;
		Collector.setMinimumTriggerBytes(FIRST_BUILD_MIN_TRIGGER_BYTES);
		firstBuildTrigger = true;
	}

	/**
	 * Gives back the pages the last builds left sparse, once no request has come for a while (`CompilerServer`): the process stops
	 * for it, which a small edit must not wait on. With no request waiting any part of the heap repays the move, but not less
	 * than the floor. The worker pool is stopped first, as in `betweenRequests`: writing the query store ran on it, and its parked
	 * threads' stack frames would hold every body that decoded.
	 */
	public static function whileIdle():Void {
		Parallel.releaseWorkers();
		Collector.compactFreeing(IDLE_COPY_LIMIT_BYTES, COMPACT_LEAST_FREED_BYTES, 0);
		Collector.trim();
	}

	/**
	 * Sets the policy of a language server (`haxeon lsp`), before its first request: called first, as `oneShotCompile` is.
	 *
	 * Cold open builds the initial workspace session before the user starts typing, so it marks with the world stopped
	 * (`FullOnly`) without concurrent floating garbage or card tables. Once the first maintenance or idle pass compacts cold-open
	 * pages, concurrent marking is turned on for low-pause interactive edits. Explicit `HAXEON_GC_*` or
	 * `HL_GC_CONCURRENT_MARK` overrides apply from startup.
	 */
	public static function languageServer():Void {
		#if !wasm
		Collector.allowMoving();
		applyProfile("interactive");
		#end
	}

	/**
	 * Performs idle LSP memory maintenance after foreground work drains: trims empty collector pages once allocation
	 * crosses `LSP_TRIM_ALLOC_BYTES`, and compacts sparse pages when both allocation and heap growth cross their bounds.
	 * Trim-only passes leave `allocatedAtRequestEnd` untouched so `whileEditorIdle` still compacts once the editor pauses.
	 */
	public static function maintainLanguageServer():Void {
		#if !wasm
		var allocated = Collector.allocatedBytes();
		if (allocated - lspLastTrimAllocated < LSP_TRIM_ALLOC_BYTES)
			return;
		var heap = Collector.heapBytes();
		if (lspLastCompactHeap <= 0)
			lspLastCompactHeap = heap;
		if (allocated - lspLastCompactAllocated >= LSP_COMPACT_ALLOC_BYTES
			&& heap - lspLastCompactHeap >= LSP_COMPACT_HEAP_GROWTH_BYTES) {
			Parallel.releaseWorkers();
			Collector.compactFreeing(LSP_COMPACT_COPY_LIMIT_BYTES, LSP_COMPACT_MIN_FREED_BYTES,
				LSP_COMPACT_MIN_FREED_FRACTION);
			finishEditorCompaction();
			return;
		}
		Collector.trim();
		lspLastTrimAllocated = allocated;
		#end
	}

	/**
	 * Whether the process allocated enough since the last editor compaction to run it again. Between two, a language server's
	 * garbage stays under the collector's trigger and its heap keeps the pages the largest request filled.
	 */
	public static function editorHasGarbage():Bool
		return Collector.allocatedBytes() - allocatedAtRequestEnd >= EDITOR_GARBAGE_BYTES;

	/** Whether `whileEditorIdle` has memory or parked worker threads to release once no message arrives for a moment. */
	public static function editorNeedsIdleCleanup():Bool
		return editorHasGarbage() || Parallel.hasWorkers();

	/**
	 * Gives back what the last requests and the background work left in a language server's heap, once no message has come for a
	 * moment (`LspDispatcher`): most of what opening a workspace or indexing it allocates is garbage right after, over pages that
	 * each keep a little of the session. Compaction runs in bounded copy steps (`LSP_IDLE_COPY_LIMIT_BYTES`) so moving live
	 * objects never spikes peak RSS above the cold-open heap. The worker pool is stopped first, as in `betweenRequests`; when
	 * only parked workers remain below the garbage threshold, they are released without a collection.
	 */
	public static function whileEditorIdle():Void {
		Parallel.releaseWorkers();
		if (!editorHasGarbage())
			return;
		var passes = 0;
		while (passes < LSP_IDLE_COMPACT_MAX_PASSES) {
			var before = Collector.heapBytes();
			var minFrac = passes == 0 ? 0.0 : LSP_IDLE_COMPACT_MIN_FREED_FRACTION;
			var moved = Collector.compactFreeing(LSP_IDLE_COPY_LIMIT_BYTES, EDITOR_COMPACT_LEAST_FREED_BYTES, minFrac);
			passes++;
			if (!moved || before - Collector.heapBytes() < LSP_IDLE_COMPACT_CONTINUE_FREED_BYTES)
				break;
		}
		finishEditorCompaction();
	}

	static function finishEditorCompaction():Void {
		if (pendingPolicy == ConcurrentMark) {
			pendingPolicy = null;
			Collector.setPolicy(ConcurrentMark);
		}
		Collector.trim();
		QueryStoreFiles.evictMapped();
		var after = Collector.allocatedBytes();
		allocatedAtRequestEnd = after;
		lspLastTrimAllocated = after;
		lspLastCompactAllocated = after;
		lspLastCompactHeap = Collector.heapBytes();
	}

	/**
	 * Collects between a server's requests, once a compile's response is out, so the next request starts from a fresh
	 * trigger: fully, or only what the request allocated when young collections are on and no full collection is due. The
	 * worker pool is stopped first: its parked threads' stack frames still hold the request's last pieces of work.
	 *
	 * After a request that allocated a large part of the heap it compacts as well where that gives back enough, and returns
	 * whether it moved: the stop is longer, after a build that was long, and the server holds the session's size from then on
	 * and not only once it has been idle.
	 */
	public static function betweenRequests():Bool {
		// Before collecting, which sets the next trigger.
		if (firstBuildTrigger) {
			firstBuildTrigger = false;
			Collector.setMinimumTriggerBytes(SERVER_MIN_TRIGGER_BYTES);
		}
		Parallel.releaseWorkers();
		compiler.ir.IrSsaVariables.IrBuilderScratch.trimThreadScratch();
		// A backend's own passes (Wasm's) edit bodies after the IR phase let its spare blocks go.
		compiler.ir.IrBody.releaseEditScratch();
		var allocated = Collector.allocatedBytes(),
			large = (allocated - allocatedAtRequestEnd).toFloat()
				>= Collector.heapBytes().toFloat() * LARGE_REQUEST_HEAP_FRACTION;
		allocatedAtRequestEnd = allocated;
		var moved = large
			&& Collector.compactFreeing(IDLE_COPY_LIMIT_BYTES, COMPACT_LEAST_FREED_BYTES, COMPACT_LEAST_FREED_FRACTION);
		if (pendingPolicy == KeepYoung) {
			// Either way collects. Young collections, where the runtime takes them, leave the next requests' collections
			// to what those requests allocate; concurrent marking, which they exclude, only moves a whole mark off the path.
			pendingPolicy = null;
			if (!Collector.setPolicy(KeepYoung))
				Collector.setPolicy(ConcurrentMark);
		} else if (!large)
			Collector.collect();
		Collector.trim();
		return moved;
	}

	static function applyProfile(defaultProfile:String):Void {
		var requested = Environment.variable("HAXEON_GC_PROFILE");
		var profile = (requested != null
			&& requested.trim() != "") ? requested.trim().toLowerCase() : defaultProfile;
		var explicitMark = Environment.variable("HAXEON_GC_CONCURRENT_MARK") != null
			|| Environment.variable("HL_GC_CONCURRENT_MARK") != null;
		var editor = defaultProfile == "interactive" && (profile == "interactive" || profile == "lsp");
		pendingPolicy = null;
		switch profile {
			case "throughput", "one-shot", "batch":
				// One-shot compiles collect at phase boundaries (`PhaseCollections`); this is for within a phase.
				Collector.setMode(Throughput);
				Collector.setMinimumTriggerBytes(ONE_SHOT_MIN_TRIGGER_BYTES);
				Collector.setLiveTriggerRatio(ONE_SHOT_LIVE_RATIO);
			case "low-memory", "compact":
				Collector.setMode(LowMemory);
			case _ if (editor && !explicitMark):
				if (Environment.variable("HL_GC_EVAC") == null)
					Collector.setEvacuation(false);
				Collector.setPolicy(FullOnly);
				Collector.setMinimumTriggerBytes(LSP_MIN_TRIGGER_BYTES);
				Collector.setLiveTriggerRatio(LSP_LIVE_TRIGGER_RATIO);
				pendingPolicy = ConcurrentMark;
			case _:
				Collector.setMode(Interactive);
				Collector.setMinimumTriggerBytes(SERVER_MIN_TRIGGER_BYTES);
				if (profile == "server")
					Collector.setLiveTriggerRatio(COMPILE_SERVER_LIVE_RATIO);
		}
		applyEnvironmentOverrides();
		// With explicit marking, even an invalid trigger override retains the interactive preset.
		if (editor && explicitMark) {
			if (Environment.variable("HAXEON_GC_LIVE_RATIO") == null)
				Collector.setLiveTriggerRatio(LSP_LIVE_TRIGGER_RATIO);
			if (Environment.variable("HAXEON_GC_MIN_TRIGGER_MB") == null)
				Collector.setMinimumTriggerBytes(LSP_MIN_TRIGGER_BYTES);
		}
		if (defaultProfile == "server" && requested == null && !explicitMark && Collector.concurrentMark()) {
			Collector.setPolicy(AutoYoung);
			pendingPolicy = KeepYoung;
		}
	}

	static function applyEnvironmentOverrides():Void {
		var minTriggerMb = parseFloatEnv("HAXEON_GC_MIN_TRIGGER_MB");
		if (minTriggerMb != null && minTriggerMb > 0.0)
			Collector.setMinimumTriggerBytes((minTriggerMb * MEGABYTE).toInt64());
		var heapTargetMb = parseFloatEnv("HAXEON_GC_HEAP_TARGET_MB");
		if (heapTargetMb != null && heapTargetMb >= 0.0)
			Collector.setHeapTargetBytes((heapTargetMb * MEGABYTE).toInt64());
		var liveRatio = parseFloatEnv("HAXEON_GC_LIVE_RATIO");
		if (liveRatio != null && liveRatio >= 0.0)
			Collector.setLiveTriggerRatio(liveRatio);
		var triggerFraction = parseFloatEnv("HAXEON_GC_TRIGGER_FRACTION");
		if (triggerFraction != null && triggerFraction > 0.0)
			Collector.setTriggerFraction(triggerFraction);
		var evac = parseBoolEnv("HAXEON_GC_EVAC");
		if (evac != null)
			Collector.setEvacuation(evac);
		var evacBudget = parseFloatEnv("HAXEON_GC_EVAC_BUDGET");
		if (evacBudget != null && evacBudget > 0.0)
			Collector.setEvacuationBudget(evacBudget);
		var evacSparsity = parseFloatEnv("HAXEON_GC_EVAC_SPARSITY");
		if (evacSparsity != null && evacSparsity >= 0.0)
			Collector.setEvacuationSparsity(evacSparsity);
		var concurrentMark = parseBoolEnv("HAXEON_GC_CONCURRENT_MARK");
		if (concurrentMark != null) {
			var applied = Collector.setPolicy(concurrentMark ? ConcurrentMark : AutoYoung);
			if (concurrentMark && !applied)
				_ = Stdio.stderr()
					.writeText("haxeon: HAXEON_GC_CONCURRENT_MARK=1 is ignored: this runtime keeps concurrent marking off (see HL_GC_CONCURRENT_MARK)\n");
		}
	}

	static function parseFloatEnv(name:String):Null<Float> {
		var raw = Environment.variable(name);
		if (raw == null)
			return null;
		var value = NumberText.parseFloat(raw.trim());
		return Math.isNaN(value) ? null : value;
	}

	static function parseBoolEnv(name:String):Null<Bool> {
		var raw = Environment.variable(name);
		if (raw == null)
			return null;
		return switch raw.trim().toLowerCase() {
			case "1", "true", "yes", "on": true;
			case "0", "false", "no", "off": false;
			case _: null;
		};
	}
}
