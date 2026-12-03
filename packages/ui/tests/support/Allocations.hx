import std.test.Expect;

/**
 * What code allocates, on the collector's count for the whole process: tests run one at a time, so while one measures,
 * what is counted is its own.
 */
class Allocations {
	/**
	 * Runs `action` under the runtime's census and expects it to allocate nothing. When it does, the census of what it
	 * allocated, by type, is written to `build/NAME-census.json`, which the failure names.
	 */
	public static function expectNone(name:String, action:Void->Void, ?location:SourceLocation):Void {
		#if wasm
		// A Wasm module cannot read its collector's count, so only the host run measures; this one checks the behaviour.
		action();
		#else
		hl.Gc.censusStart(0);
		var before = hl.Gc.totalAllocated();
		action();
		var allocated = hl.Gc.totalAllocated() - before;
		hl.Gc.censusStop();
		if (allocated != 0) {
			var census = 'build/$name-census.json';
			hl.Gc.censusDump(census);
			Expect.fail('$name allocated $allocated bytes; what it allocated, by type, is in $census', location);
		}
		hl.Gc.censusReset();
		#end
	}
}
