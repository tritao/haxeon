import compiler.ffi.ProcessOutputCapture;
import std.process.Environment;

class ProcessOutputCaptureMain {
	static function main():Void {
		var arguments = Environment.arguments();
		if (arguments.indexOf("--emit-pipe-flood") >= 0) {
			emitPipeFlood();
			return;
		}
		testIterators();

		var runtime = option(arguments, "--runtime="),
			program = option(arguments, "--program=");
		if (runtime == null || program == null)
			throw "Process capture test requires --runtime and --program";
		var result = ProcessOutputCapture.capture(runtime, [program, "--emit-pipe-flood"], 4096, 10);
		expect(result.exitCode == 0, 'flood child should exit successfully: ${result.exitCode}');
		expect(result.stdout.byteLength() == 256 * 1024, "stdout should be completely drained while stderr is full");
		expect(result.stderr.byteLength() == 4096 && result.stderrTruncated,
			"stderr capture should be bounded while excess bytes are still drained");
		var complete = ProcessOutputCapture.capture(runtime, [program, "--emit-pipe-flood"], null, 10);
		expect(complete.exitCode == 0, 'unbounded flood child should exit successfully: ${complete.exitCode}');
		expect(complete.stderr.byteLength() == 256 * 1024
			&& !complete.stderrTruncated, "semantic subprocess output should be retained without a diagnostic cap");
		println("PASS: subprocess output capture drains both pipes and supports complete semantic output");
	}

	static function testIterators():Void {
		var values = [10, 20], iterator = values.iterator();
		expect(iterator.hasNext() && iterator.next() == 10, "array iterator should yield its first value");
		expect(iterator.hasNext() && iterator.next() == 20 && !iterator.hasNext(),
			"array iterator should advance independently");
		expect(values.length == 2 && values[0] == 10, "array iteration must not mutate its source");
		var mapped:Map<String, Int> = ["answer" => 42], keys = mapped.keys();
		expect(keys.hasNext() && keys.next() == "answer" && !keys.hasNext(),
			"map key iterators should retain their element type and state");
		var total = 0;
		for (key in mapped.keys())
			total += mapped.get(key);
		expect(total == 42, "for-in should consume map iterators");
	}

	static function option(arguments:Array<String>, prefix:String):Null<String> {
		for (argument in arguments)
			if (argument.startsWith(prefix))
				return argument.removePrefix(prefix);
		return null;
	}

	static function emitPipeFlood():Void {
		var chunkBuilder = new std.text.StringBuilder();
		for (_ in 0...4096)
			chunkBuilder.append("e");
		var chunk = chunkBuilder.toString();
		for (_ in 0...64)
			platform.Console.writeError(chunk);
		platform.Console.flushError();
		for (_ in 0...64)
			platform.Console.write(chunk);
		platform.Console.flush();
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
