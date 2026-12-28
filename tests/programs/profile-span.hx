#if !wasm
import std.memory.Collector;
#end
import std.profile.ProfileCounter;
import std.profile.ProfileSpan;

function spans():Void {
	ProfileSpan.begin("outer");
	ProfileSpan.begin("inner span with ünïcode");
	ProfileCounter.set("counter", 1.5);
	ProfileSpan.end("inner span with ünïcode");
	ProfileSpan.end("outer");
}

function main():Int {
	spans();
	#if !wasm
	// Nothing records, so they cost a frame loop no allocation.
	var before = Collector.allocations();
	spans();
	if (Collector.allocations() != before)
		return 1;
	#end
	return 42;
}
