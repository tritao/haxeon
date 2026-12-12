package compiler.tools;

import compiler.core.Parallel;
import portable.Collector;
import portable.CollectorMode;

/**
 * The garbage collector's policy for a compiler process, chosen by what the process is.
 *
 * A one-shot compile is short and keeps a large live heap until it exits, so the runtime's default trigger re-marks that heap
 * many times. It collects at its phase boundaries (`PhaseCollections`) and within a phase only after a fixed trigger: the
 * peak follows that trigger, while below it the collections within the long phases multiply.
 *
 * A compile server keeps its session live across requests, so its memory is that session plus what a request allocates. It
 * collects once after each compile's response, off the edit's path, and during a request only once it has allocated a fixed
 * fraction of what that collection found alive: a small edit then runs without a collection, and the peak stays a bounded
 * multiple of the session. A heap-sized trigger would instead grow with the garbage the heap keeps pages for.
 *
 * A compile server and a language server mark concurrently: a full collection pauses only twice and briefly while worker
 * threads mark, for a write barrier while they do, so an edit never waits on a whole mark of the session. A language server,
 * which answers while the user types, takes the `Interactive` preset with the compile server's trigger floor, as it keeps a
 * session as large. The throughput profile, and so a one-shot compile, keeps marking with the world stopped, which costs it
 * fewer instructions (docs/design/COLLECTOR_PLAN.md). `HAXEON_GC_CONCURRENT_MARK` or `HL_GC_CONCURRENT_MARK` set either way
 * wins in every profile.
 *
 * `HAXEON_GC_PROFILE` (`throughput`, `server`, `interactive`, `low-memory`) and `HAXEON_GC_MIN_TRIGGER_MB`,
 * `HAXEON_GC_LIVE_RATIO`, `HAXEON_GC_TRIGGER_FRACTION`, `HAXEON_GC_EVAC`, `HAXEON_GC_EVAC_BUDGET`,
 * `HAXEON_GC_EVAC_SPARSITY` and `HAXEON_GC_CONCURRENT_MARK` override the default policy at startup.
 */
class ProcessMemory {
	static inline final MEGABYTE = 1024.0 * 1024.0;
	static inline final SERVER_MIN_TRIGGER_BYTES = 64.0 * MEGABYTE;

	/** A server's trigger: the bytes allocated since the last collection, as a multiple of what that collection found alive. */
	static inline final SERVER_LIVE_RATIO = 0.75;

	static inline final DEFAULT_EVAC_BUDGET = 0.20;
	static inline final DEFAULT_EVAC_SPARSITY = 0.25;

	/** Sets the policy of a process that compiles once and exits. */
	public static function oneShotCompile():Void
		applyProfile("throughput");

	/** Sets the policy of a compile server, before its first request. */
	public static function compileServer():Void
		applyProfile("server");

	/** Sets the policy of a language server (`haxeon lsp`), before its first request. */
	public static function languageServer():Void
		applyProfile("interactive");

	/**
	 * Collects between a server's requests, once a compile's response is out, so the next request starts from a fresh
	 * trigger: fully, or only what the request allocated when young collections are on and no full collection is due. The
	 * worker pool is stopped first: its parked threads' stack frames still hold the request's last pieces of work.
	 */
	public static function betweenRequests():Void {
		Parallel.releaseWorkers();
		Collector.collect();
		Collector.trim();
	}

	static function applyProfile(defaultProfile:String):Void {
		var requested = Sys.getEnv("HAXEON_GC_PROFILE");
		var profile = requested != null
			&& StringTools.trim(requested) != "" ? StringTools.trim(requested).toLowerCase() : defaultProfile;
		switch profile {
			case "throughput", "one-shot", "batch":
				applyCollectorMode(Throughput);
			case "interactive", "lsp":
				applyCollectorMode(Interactive);
				Collector.setMinimumTriggerBytes(SERVER_MIN_TRIGGER_BYTES);
			case "low-memory", "compact":
				applyCollectorMode(LowMemory);
			case _:
				Collector.setMinimumTriggerBytes(SERVER_MIN_TRIGGER_BYTES);
				Collector.setLiveTriggerRatio(SERVER_LIVE_RATIO);
				applyEvacuationDefaults(true, DEFAULT_EVAC_BUDGET, DEFAULT_EVAC_SPARSITY);
				applyConcurrentMarkDefault(true);
		}
		applyEnvironmentOverrides();
	}

	/**
	 * Applies a `CollectorMode` preset while leaving any explicitly pinned `HL_GC_EVAC*` VM environment variables
	 * untouched; the preset itself leaves a pinned `HL_GC_CONCURRENT_MARK` alone.
	 */
	static function applyCollectorMode(mode:CollectorMode):Void {
		if (Sys.getEnv("HL_GC_EVAC") == null && Sys.getEnv("HL_GC_EVAC_BUDGET_PCT") == null
			&& Sys.getEnv("HL_GC_EVAC_SPARSITY_PCT") == null) {
			Collector.setMode(mode);
			return;
		}
		switch mode {
			case Throughput:
				Collector.setMinimumTriggerBytes(384.0 * MEGABYTE);
				Collector.setLiveTriggerRatio(0.0);
				applyEvacuationDefaults(true, DEFAULT_EVAC_BUDGET, DEFAULT_EVAC_SPARSITY);
			case Interactive:
				Collector.setMinimumTriggerBytes(32.0 * MEGABYTE);
				Collector.setLiveTriggerRatio(SERVER_LIVE_RATIO);
				if (Sys.getEnv("HL_GC_EVAC") == null)
					Collector.setEvacuation(false);
				applyConcurrentMarkDefault(true);
			case LowMemory:
				Collector.setMinimumTriggerBytes(32.0 * MEGABYTE);
				Collector.setLiveTriggerRatio(0.50);
				applyEvacuationDefaults(true, 0.30, 0.15);
		}
	}

	/**
	 * Turns concurrent marking on or off unless the environment pins it: `HAXEON_GC_CONCURRENT_MARK`, which
	 * `applyEnvironmentOverrides` applies, or `HL_GC_CONCURRENT_MARK`, which the VM read at startup. Turning it on collects
	 * once with the world stopped, so a pinned off never turns it on first.
	 */
	static function applyConcurrentMarkDefault(enabled:Bool):Void {
		if (parseBoolEnv("HAXEON_GC_CONCURRENT_MARK") == null && Sys.getEnv("HL_GC_CONCURRENT_MARK") == null)
			Collector.setConcurrentMark(enabled);
	}

	/** Applies evacuation defaults unless the caller explicitly pinned the low-level `HL_GC_EVAC*` VM variables. */
	static function applyEvacuationDefaults(enabled:Bool, budget:Float, sparsity:Float):Void {
		if (Sys.getEnv("HL_GC_EVAC") == null)
			Collector.setEvacuation(enabled);
		if (Sys.getEnv("HL_GC_EVAC_BUDGET_PCT") == null)
			Collector.setEvacuationBudget(budget);
		if (Sys.getEnv("HL_GC_EVAC_SPARSITY_PCT") == null)
			Collector.setEvacuationSparsity(sparsity);
	}

	static function applyEnvironmentOverrides():Void {
		var minTriggerMb = parseFloatEnv("HAXEON_GC_MIN_TRIGGER_MB");
		if (minTriggerMb != null && minTriggerMb > 0.0)
			Collector.setMinimumTriggerBytes(minTriggerMb * MEGABYTE);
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
		if (concurrentMark != null && Collector.setConcurrentMark(concurrentMark) != concurrentMark)
			Sys.stderr()
				.writeString("haxeon: HAXEON_GC_CONCURRENT_MARK=1 is ignored: this runtime keeps concurrent marking off (see HL_GC_CONCURRENT_MARK)\n");
	}

	static function parseFloatEnv(name:String):Null<Float> {
		var raw = Sys.getEnv(name);
		if (raw == null)
			return null;
		var value = Std.parseFloat(StringTools.trim(raw));
		return Math.isNaN(value) ? null : value;
	}

	static function parseBoolEnv(name:String):Null<Bool> {
		var raw = Sys.getEnv(name);
		if (raw == null)
			return null;
		return switch StringTools.trim(raw).toLowerCase() {
			case "1", "true", "yes", "on": true;
			case "0", "false", "no", "off": false;
			case _: null;
		};
	}
}
