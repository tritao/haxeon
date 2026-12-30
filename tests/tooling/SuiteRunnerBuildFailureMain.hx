import cli.dev.SuiteRunner;
import compiler.core.Paths;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.process.Environment;

/** A failed native setup must make the gate itself fail, before running any suite. */
class SuiteRunnerBuildFailureMain {
	static function main():Void {
		var temp = Environment.variable("TMPDIR");
		if (temp == null || temp == "") throw "TMPDIR is required";
		var work = Paths.join([temp, 'suite-build-failure-${SystemRandom.next(0x3fffffff)}']);
		HostFiles.createDirectory(work);
		try {
			check(work);
		} catch (error:Dynamic) {
			remove(work);
			throw error;
		}
		remove(work);
		println("PASS: a failed gate build returns a failure status");
	}

	static function check(work:String):Void {
		HostFiles.createDirectory(Paths.join([work, "tests"]));
		HostFiles.createDirectory(Paths.join([work, "scripts"]));
		HostFiles.writeText(Paths.join([work, "tests", "suites.txt"]), "dummy quick -- exit 0\n");
		var build = Paths.join([work, "scripts", "build-native.sh"]);
		HostFiles.writeText(build, "#!/bin/sh\nexit 73\n");
		if (ProcessStatus.run("chmod", ["+x", build]) != 0) throw "Cannot mark build fixture executable";
		if (ProcessStatus.run("git", ["init", "-q", work]) != 0) throw "Cannot initialize gate fixture";
		var status = SuiteRunner.run(work, {mode: "quick", jobs: 1, gate: true});
		if (status == 0) throw "Gate returned success after native setup failed";
		var gate = Paths.join([work, "out", "gate"]), runs = HostFiles.readDirectory(gate);
		if (runs.length != 1) throw "Expected one gate report";
		var summary = HostFiles.readText(Paths.join([gate, runs[0], "summary.txt"]));
		if (!summary.contains("build: FAILED") || !summary.contains("exit: 1"))
			throw "Gate report did not record the build failure";
	}

	static function remove(path:String):Void {
		if (!HostFiles.exists(path)) return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path)) remove(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else HostFiles.deleteFile(path);
	}
}
