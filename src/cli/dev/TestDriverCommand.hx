package cli.dev;

import build.HashLinkPath;
import platform.Console;
import platform.HostFiles;
import platform.ProcessStatus;
import project.Sdk;
import std.fs.Files;
import std.process.Environment;

/**
 * `haxeon dev test-driver [jobs] [--suite NAMES] [--test REGEX] [--list]`: the test driver, with the options after the job count
 * passed to it (tests/driver/TestDriver.hx).
 *
 * The driver's first step is the native build, which publishes the VM by rename: this process and the driver keep running on
 * the file they started from. Program cases compile in compile servers prebuilt to HashLink (`HAXEON_COMPILER_SERVER_HL`), and
 * both tools come from the tool cache unless `HAXEON_BUILD_HL` or `HAXEON_COMPILER_SERVER_HL` pin a build.
 */
class TestDriverCommand {
	public static function run(arguments:Array<String>, home:String):Int {
		var jobs = "4", options = arguments;
		if (arguments.length > 0 && !arguments[0].startsWith("-")) {
			jobs = arguments[0];
			options = arguments.slice(1);
		}
		var vm = HashLinkPath.executable(Sdk.ofCheckout(home));
		if (!HostFiles.exists(vm)) {
			Console.writeError('Missing $vm; build the native runtime first (scripts/build-native)\n');
			return 1;
		}
		var artifacts = new ToolArtifacts(home), buildTool = pinned("HAXEON_BUILD_HL");
		if (buildTool == null)
			buildTool = artifacts.resolve({main: "cli.dev.BuildMain", classPaths: [], defines: []});
		if (pinned("HAXEON_COMPILER_SERVER_HL") == null)
			Environment.setVariable("HAXEON_COMPILER_SERVER_HL",
				artifacts.resolve({main: "cli.CompilerServer", classPaths: [], defines: []}));
		// The driver's progress as it happens, also into a pipe or a CI log (unless the caller chose).
		if (Environment.variable("HL_STDOUT_FLUSH") == null)
			Environment.setVariable("HL_STDOUT_FLUSH", "1");
		var previous = Files.workingDirectory().toString();
		_ = Files.setWorkingDirectory(home);
		var status = ProcessStatus.run(vm, [buildTool, "test", jobs].concat(options));
		_ = Files.setWorkingDirectory(previous);
		return status;
	}

	static function pinned(variable:String):Null<String> {
		var value = Environment.variable(variable);
		return value == null || value == "" ? null : value;
	}
}
