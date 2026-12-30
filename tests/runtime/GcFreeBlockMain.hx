import platform.ProcessStatus;
import std.process.Environment;

class GcFreeBlockMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-gc-free-block.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
