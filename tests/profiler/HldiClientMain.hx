import profiler.DiagnosticsClient;
import profiler.ProfilerSession;
import runtime.NumberText;
import std.process.Environment;
import std.time.Instant;

class HldiClientMain {
	static function require(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		var args = Environment.arguments();
		if (args.length < 1 || args.length > 2)
			throw "Usage: hldi-client-test.hl PORT [TOKEN]";
		var port = NumberText.parseIntPrefix(args[0]);
		if (port == null)
			throw "Invalid port";

		var client = new DiagnosticsClient("127.0.0.1", port, 3.0, args.length == 2 ? args[1] : null);
		require(client.hello.version == 2, "unexpected protocol version");
		require(client.hello.capabilities & (DiagnosticsClient.CAP_PROFILER | DiagnosticsClient.CAP_SYMBOLS) == 3,
			"missing profiler capabilities");
		var session = new ProfilerSession(client);
		try {
			session.start(500);
			require(session.bufferCapacity > 0, "expected profiler buffer capacity telemetry");
			require(session.requestedSampleRate == 500, "expected profiler rate telemetry");
			var metadata = session.metadata;
			if (metadata == null)
				throw "expected metadata";
			require(metadata.schema == 4, "expected schema 4 metadata");
			require(metadata.symbols.length > 0, "expected JIT symbols");
			var sourceMappings = 0;
			for (symbol in metadata.symbols)
				for (location in symbol.lines) {
					require(location.endOffset > location.offset, "expected a non-empty opcode range");
					sourceMappings++;
				}
			require(sourceMappings > 0, "expected source mappings");

			var deadline = Instant.now().after(5.0);
			while (Instant.now().isBefore(deadline)
				&& (session.samples == 0 || session.functionAggregates().length == 0
				|| session.stackAggregates().length == 0))
				session.poll(1024 * 1024, 0.05);
			session.pause();
			var snapshot = session.snapshot();
			require(snapshot.samples > 0, "expected profiler samples");
			require(snapshot.functions.length > 0, "expected function aggregates");
			require(snapshot.stacks.length > 0, "expected stack aggregates");
			println('HLDI client OK: pid=${client.hello.processId} symbols=${metadata.symbols.length} lines=$sourceMappings samples=${snapshot.samples} unresolved=${snapshot.unresolvedFrames}');
		} catch (error:Dynamic) {
			session.close();
			throw error;
		}
		session.close();
	}
}
