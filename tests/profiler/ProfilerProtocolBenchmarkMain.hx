import compiler.core.JsonValues;
import profiler.ProfilerArguments;
import profiler.ProfilerService;
import runtime.NumberText;
import std.process.Environment;
import std.thread.Mutex;
import std.time.Clock;

class ProfilerProtocolBenchmarkMain {
	/** The arguments of a command whose options are the JSON object `options`. */
	static function arguments(options:String):ProfilerArguments
		return new ProfilerArguments([JsonValues.parse(options)]);

	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 || args.length == 2 ? NumberText.parseIntPrefix(args[0]) : null,
			// Seconds of streaming per rate; test-profiler-clients.sh passes fewer, to check the benchmark still runs.
			window = args.length == 2 ? NumberText.parseFloat(args[1]) : 1.5;
		if (port == null || !(window > 0))
			throw "Usage: profiler-protocol-benchmark.hl PORT [SECONDS]";
		var service = new ProfilerService(),
			mutex = new Mutex(),
			sizes:Array<Int> = [];
		service.setEmitter((method, params) -> {
			mutex.acquire();
			// The size of the message without its `jsonrpc` envelope.
			sizes.push('{"method":"$method","params":$params}'.byteLength());
			mutex.release();
		});
		service.execute("haxeon.profiler.connect", arguments('{"port":$port,"timeoutSeconds":3.0}'));
		for (rate in [100, 250, 1000]) {
			mutex.acquire();
			sizes.truncate(0);
			mutex.release();
			service.execute("haxeon.profiler.reset", new ProfilerArguments([]));
			service.execute("haxeon.profiler.start", arguments('{"sampleRate":$rate,"pollIntervalMs":100}'));
			Clock.sleep(window);
			service.execute("haxeon.profiler.pause", new ProfilerArguments([]));
			mutex.acquire();
			var total = 0, peak = 0;
			for (size in sizes) {
				total += size;
				if (size > peak)
					peak = size;
			}
			var count = sizes.length;
			mutex.release();
			if (count < 5)
				throw 'too few profiler messages at $rate Hz';
			println('rate=$rate messages=$count averageBytes=${Math.round(total / count)} peakBytes=$peak bytesPerSecond=${Math.round(total / window)}');
		}
		service.close();
	}
}
