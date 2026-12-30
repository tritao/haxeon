import platform.ProcessStatus;
import std.process.Environment;

class GcAllocationPathsMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-gc-allocation-paths.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
