import platform.ProcessStatus;
import std.process.Environment;

class JitBoxedAllocationMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-jit-boxed-allocation.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
