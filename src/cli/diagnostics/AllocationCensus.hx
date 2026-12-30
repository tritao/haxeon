package cli.diagnostics;

import runtime.NumberText;
import std.memory.Collector;
import std.process.Environment;

/**
 * A diagnostic for where a build allocates. With HAXEON_COMPILER_ALLOC_CENSUS=<file> the worker counts every allocation by type while a
 * build runs and samples the call stack once per HAXEON_COMPILER_ALLOC_CENSUS_BYTES allocated bytes (default 1 MiB), then writes the
 * runtime's census (`gc_census_dump`: counts and bytes by type, sampled stacks with their bytes) to the file. Counting forces every
 * allocation through the ordinary allocator, so a build under it is slower and its times are not measurements. Read the file with
 * `haxeon heap allocations`.
 */
class AllocationCensus {
	public static function begin():Bool {
		var file = Environment.variable("HAXEON_COMPILER_ALLOC_CENSUS");
		if (file == null || file == "")
			return false;
		var bytes = Environment.variable("HAXEON_COMPILER_ALLOC_CENSUS_BYTES"),
			every = bytes == null ? 1 << 20 : NumberText.parseIntPrefix(bytes);
		Collector.startCensus(every ?? 1 << 20);
		return true;
	}

	/** Stops the census begun by `begin` and writes it. */
	public static function end():Void {
		var file = Environment.variable("HAXEON_COMPILER_ALLOC_CENSUS");
		Collector.stopCensus();
		if (file != null)
			Collector.writeCensus(file);
	}
}
