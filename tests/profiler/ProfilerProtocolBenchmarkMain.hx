import profiler.ProfilerArguments;
import profiler.ProfilerService;
import runtime.NumberText;
import std.process.Environment;
import std.thread.Mutex;
import std.time.Clock;

class ProfilerProtocolBenchmarkMain {
	static function main():Void {
		var args = Environment.arguments(),
			port = args.length == 1 ? NumberText.parseIntPrefix(args[0]) : null;
		if (port == null)
			throw "Usage: profiler-protocol-benchmark.hl PORT";
		var service = new ProfilerService(),
			mutex = new Mutex(),
			sizes:Array<Int> = [];
		service.setEmitter((method, params) -> {
			mutex.acquire();
			// The size of the message without its `jsonrpc` envelope.
			sizes.push('{"method":"$method","params":$params}'.byteLength());
			mutex.release();
		});
		service.execute("haxeon.profiler.connect", new ProfilerArguments([{port: port, timeoutSeconds: 3.0}]));
		for (rate in [100, 250, 1000]) {
			mutex.acquire();
			sizes.truncate(0);
			mutex.release();
			service.execute("haxeon.profiler.reset", new ProfilerArguments([]));
			service.execute("haxeon.profiler.start", new ProfilerArguments([{sampleRate: rate, pollIntervalMs: 100}]));
			Clock.sleep(1.5);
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
			println('rate=$rate messages=$count averageBytes=${Math.round(total / count)} peakBytes=$peak bytesPerSecond=${Math.round(total / 1.5)}');
		}
		service.close();
	}
}
