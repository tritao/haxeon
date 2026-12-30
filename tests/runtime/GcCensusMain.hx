import platform.ProcessStatus;
import std.process.Environment;

class GcCensusMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-gc-census.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
