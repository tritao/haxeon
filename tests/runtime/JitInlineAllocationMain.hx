import platform.ProcessStatus;
import std.process.Environment;

class JitInlineAllocationMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-jit-inline-allocation.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
