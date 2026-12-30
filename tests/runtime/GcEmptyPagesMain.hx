import platform.ProcessStatus;
import std.process.Environment;

class GcEmptyPagesMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-gc-empty-pages.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
