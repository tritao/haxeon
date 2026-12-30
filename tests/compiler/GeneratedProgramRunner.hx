using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler.CompileResult;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import runtime.ValueText;
import std.fs.Files;
import std.process.Environment;
import std.time.Clock;

/** Executes a reduced compiler regression on the shipped HashLink runtime. */
class GeneratedProgramRunner {
	public static function exitCode(compiled:CompileResult):Int {
		var directory = Files.workingDirectory().toString() + "/out/test-tools";
		if (!HostFiles.exists(directory))
			HostFiles.createDirectory(directory);
		var path = directory + "/effects-" + (ValueText.of(Clock.unixTime())).replace(".",
			"-") + "-" + SystemRandom.next(0x7fffffff) + ".hl";
		HostFiles.writeBytes(path, compiled.artifact.hashLink().hashLinkBytes().toBytes());
		var status:Int;
		try {
			status = ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
		} catch (error:Dynamic) {
			HostFiles.deleteFile(path);
			throw error;
		}
		HostFiles.deleteFile(path);
		// An exit code has eight bits, but Windows gives the whole number; a crash there is a status code far above these.
		return status > 0xff && status <= 0xffff ? status & 0xff : status;
	}
}
