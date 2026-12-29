package compiler.core;

import compiler.core.ErrorStream;
import std.memory.Collector;
import std.process.Environment;
import std.time.Clock;

/**
 * Phase marks for finding what sets the compiler's peak memory (`scripts/peak-census.sh`), a no-op unless asked for.
 *
 * With `HAXEON_PEAK_MARKS` set, each mark prints `mark NAME SECONDS` to stderr, for a timeline of resident memory by phase.
 * With `HAXEON_PEAK_CENSUS` naming marks (comma-separated, or `all`), each also runs the runtime's heap census (`hl_gc_census`, which
 * collects first unless `HL_GC_CENSUS_NOGC` is set): live bytes by type, owner and root path, and pages by size class.
 */
class PeakProbe {
	@:processWide("a diagnostic switch read once from the environment")
	static var state = -1;
	@:processWide("a diagnostic switch read once from the environment")
	static var censusAt:Null<String> = null;

	/** Whether marks print: a caller that builds a mark's name checks this first. */
	public static function on():Bool {
		if (state < 0) {
			censusAt = Environment.variable("HAXEON_PEAK_CENSUS");
			state = Environment.variable("HAXEON_PEAK_MARKS") != null || censusAt != null ? 1 : 0;
		}
		return state == 1;
	}

	public static function mark(name:String, ?detail:String):Void {
		if (!on())
			return;
		ErrorStream.write("mark " + name + " " + Std.string(Clock.unixTime())
			+ (detail == null ? "" : " " + detail) + "\n");
		var at = censusAt;
		if (at != null && (at == "all" || at.split(",").indexOf(name) >= 0))
			census(name);
	}

	static function census(name:String):Void {
		Collector.printLiveCensus(name);
	}
}
