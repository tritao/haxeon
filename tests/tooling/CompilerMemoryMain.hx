import build.execution.CompilerMemory;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * A compile starts when what it still takes fits beside what the compiles under way still take, and what is under way is known
 * from reservations that end with their client.
 */
class CompilerMemoryMain {
	static function main():Void {
		expect(CompilerMemory.missing(3, 10, []) <= 0, "a compile that fits starts");
		expect(CompilerMemory.missing(3, 10, [{expected: 9, resident: 1}]) == 1,
			"what a compile under way still takes is not free");
		expect(CompilerMemory.missing(3, 10, [{expected: 9, resident: 12}]) <= 0,
			"a compile that took more than expected gives none back");
		expect(CompilerMemory.missing(0, -5, [{expected: 9, resident: 1}]) <= 0,
			"a worker that has its memory never waits");

		if (CompilerMemory.measured) {
			expect(CompilerMemory.free(0, null) > CompilerMemory.free(5, 1),
				"a limit leaves less than the machine has");
			expect(CompilerMemory.free(5, 1) <= -4, "workers beyond the limit leave nothing");
			expect(CompilerMemory.idleExcess(5, 1) >= 4, "idle workers give back what is beyond the limit");
		}

		var directory = HostFiles.fullPath(".") + "/out/compiler-memory-test-" + SystemRandom.next(0x3fffffff),
			output = "0123456789abcdef";
		HostFiles.createDirectory(directory);
		var megabyte = 1048576.0,
			first = CompilerMemory.reserve(directory, output, 10 * megabyte),
			second = CompilerMemory.reserve(directory, output, 30 * megabyte);
		expect(CompilerMemory.running(directory).get(output) == 30 * megabyte,
			"requests for one output share a worker");
		second();
		expect(CompilerMemory.running(directory).get(output) == 10 * megabyte, "a compile that ended is gone");
		first();
		expect(!CompilerMemory.running(directory).exists(output), "no compile is left");
		expect(HostFiles.readDirectory(directory).length == 0, "reservations leave no files");
		HostFiles.deleteDirectory(directory);
		println("compiler memory passed");
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
