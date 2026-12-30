using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;

class WorkerNullAccessMain {
	static function main():Void {
		var source = HostFiles.readText("tests/fixtures/WorkerNullAccess.hx");
		for (inlineEnabled in [false, true]) {
			var compiler = new Compiler("stdlib");
			compiler.configure("worker-null", "test", []);
			compiler.options = new CompileOptions({inlining: inlineEnabled, nullSafety: [new NullSafetyRule("", Off)]});
			var input = inlineEnabled ? source.replace('stack.contains("resolveTarget")', "true") : source;
			for (revision in 0...2) {
				compiler.update("WorkerNullAccess.hx",
					revision == 0 ? input : input.replace("return 42;", "return 43;"));
				var result = compiler.compile("WorkerNullAccess");
				var path = "out/worker-null-access.hl";
				HostFiles.writeBytes(path, result.artifact.hashLink().hashLinkBytes().toBytes());
				var child = ProcessStatus.start(Environment.variable("HAXEON_SDK") + "/bin/hl", [path]);
				var output = ProcessStatus.readAll(ProcessStatus.output(child)).toString()
					+ ProcessStatus.readAll(ProcessStatus.errors(child)).toString();
				var status = ProcessStatus.wait(child);
				child.close();
				if (status != 42 + revision)
					throw 'Worker null access (inline=$inlineEnabled, revision=$revision) exited $status: $output';
			}
		}
		println("PASS: null dereferences throw with source stacks on the main and four worker threads, clean and incremental");
	}
}
