// trace, println, the clock and the host's arguments reach the host through the HaxeonHost interface on both Wasm backends; (@formatter:off: the expected trace names line 7)
// the harness checks the text and timestamp the host saw.
import std.time.Clock;
import std.time.Instant;

function main():Int {
	trace("host trace");
	var now = Clock.unixTime() * 1000;
	println(now > 1.6e12 ? "host println" : "host date");
	// The λ is written a byte at a time: the host takes text, so the output holds a character's start until its end comes.
	_ = std.io.Stdio.stdout().writeText("stdout ");
	var lambda = std.bytes.Bytes.ofString("λ"), output = std.io.Stdio.stdout();
	if (!output.write(lambda, 0, 1).isOk() || !output.write(lambda, 1, 1).isOk())
		return 3;
	_ = std.io.Stdio.stdout().flush();
	if (!std.io.Stdio.stderr().writeText("stderr 雪").isOk() || !std.io.Stdio.stderr().flush().isOk())
		return 4;
	#if wasm
	if (std.io.Stdio.stdin().read(lambda).isOk())
		return 5;
	#end
	#if !wasmgc
	// The harness starts the program with these two arguments.
	if ([for (i in 0...runtime.wasm.HaxeonHost.argument_count()) runtime.wasm.HaxeonHost.argument(i)].join("|") != "--page=controls|λ 雪")
		return 2;
	#end
	var elapsed = Instant.now().elapsed();
	return Math.isFinite(elapsed) && elapsed >= 0 ? 42 : 1;
}
