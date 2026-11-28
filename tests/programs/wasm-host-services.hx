// trace, Sys.println, Date.now and Sys.args reach the host through the HaxeonHost interface on both Wasm backends; (@formatter:off: the expected trace names line 4)
// the harness checks the text and timestamp the host saw.
function main():Int {
	trace("host trace");
	var now = Date.now().getTime();
	Sys.println(now > 1.6e12 ? "host println" : "host date");
	// The λ is written a byte at a time: the host takes text, so the output holds a character's start until its end comes.
	Sys.stdout().writeString("stdout ");
	var lambda = haxe.io.Bytes.ofString("λ"), output = std.io.Standard.output();
	if (!output.write(lambda, 0, 1).isOk() || !output.write(lambda, 1, 1).isOk())
		return 3;
	Sys.stdout().flush();
	if (!std.io.Standard.error().writeText("stderr 雪").isOk() || !std.io.Standard.error().flush().isOk())
		return 4;
	#if wasm
	if (std.io.Standard.input().read(lambda).isOk())
		return 5;
	#end
	#if !wasmgc
	// The harness starts the program with these two arguments.
	if (Sys.args().join("|") != "--page=controls|λ 雪")
		return 2;
	#end
	var start = Sys.monotonicTime();
	var end = Sys.monotonicTime();
	return Math.isFinite(start) && Math.isFinite(end) && end >= start ? 42 : 1;
}
