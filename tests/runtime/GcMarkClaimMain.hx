import platform.ProcessStatus;
import std.process.Environment;

class GcMarkClaimMain {
	static function main():Void {
		var status = ProcessStatus.run("bash", ["tests/integration/test-gc-mark-claim.sh"]);
		if (status != 0)
			Environment.exit(status);
	}
}
