import platform.ProcessStatus;
import std.process.Environment;

class GcOwnerPagesMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-gc-owner-pages.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
