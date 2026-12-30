import std.bytes.Bytes;
import std.io.Stdio;
import std.process.Environment;
import std.thread.Thread;
import std.time.Clock;

/** Exercise the driver's concurrent stream drains, with a deadline if either pipe stalls. */
class DriverPipeFlood {
	static function main():Void {
		Thread.spawn("test", () -> {
			Clock.sleep(30);
			Environment.exit(124);
		});
		var bytes = Bytes.alloc(220000);
		bytes.fill(0, bytes.length, 120);
		var output = Environment.arguments()[0] == "stdout" ? Stdio.stdout() : Stdio.stderr();
		_ = output.write(bytes).unwrap();
		_ = output.flush().unwrap();
		Environment.exit(0);
	}
}
