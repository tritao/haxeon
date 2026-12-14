package compiler.core;

import portable.Collector;

/**
 * Phase marks for finding what sets the compiler's peak memory (`scripts/peak-census.sh`), a no-op unless asked for.
 *
 * With `HAXEON_PEAK_MARKS` set, each mark prints `mark NAME SECONDS` to stderr, for a timeline of resident memory by phase.
 * With `HAXEON_PEAK_CENSUS` naming marks (comma-separated, or `all`), each also runs the runtime's heap census (`hl_gc_census`, which
 * collects first unless `HL_GC_CENSUS_NOGC` is set): live bytes by type, owner and root path, and pages by size class.
 */
@:nullSafety(Strict)
class PeakProbe {
	@:processWide("a diagnostic switch read once from the environment")
	static var state = -1;
	@:processWide("a diagnostic switch read once from the environment")
	static var censusAt:Null<String> = null;

	/** Whether marks print: a caller that builds a mark's name checks this first. */
	public static function on():Bool {
		if (state < 0) {
			censusAt = Sys.getEnv("HAXEON_PEAK_CENSUS");
			state = Sys.getEnv("HAXEON_PEAK_MARKS") != null || censusAt != null ? 1 : 0;
		}
		return state == 1;
	}

	public static function mark(name:String, ?detail:String):Void {
		if (!on())
			return;
		Sys.stderr().writeString("mark " + name + " " + Std.string(Sys.time())
			+ (detail == null ? "" : " " + detail) + "\n");
		var at = censusAt;
		if (at != null && (at == "all" || at.split(",").indexOf(name) >= 0))
			census(name);
	}

	static function census(name:String):Void {
		Collector.printLiveCensus(name);
	}
}
