import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import sys.FileSystem;
import sys.io.File;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * A Wasm build is the Wasm session backend's: it builds the module during the build and runs no HashLink assembly, a warm edit
 * checking its reuse builds the module a cold build does, a build that reuses its IR keeps the module it was built with, and a
 * build the Wasm backend rejects rolls back with the candidate, module cache included.
 *
 * A warm edit compares with a cold build only checking its reuse (`--check-reuse`): a build that reuses functions' encoded bodies
 * leaves out the folding of identical functions and data segments a cold build does (`WasmModulePipeline.finalizeAndEncode`),
 * where the check lowers every function again, requires each reused body to be what that lowering gives, and folds as a cold
 * build does.
 */
class WasmBackendSessionMain {
	static final initial =
		"function main():Int { var values = [1, 2, 3]; var total = 0; for (value in values) total += value; return total + 36; }";
	static final edited =
		"function main():Int { var values = [1, 2, 3, 4]; var total = 0; for (value in values) total += value; return total + 32; }";

	static function compiler(target:String, checkReuse = false):Compiler {
		var result = new Compiler("stdlib");
		result.livePatching = false;
		result.developmentMetadata = false;
		result.configure("wasm-session-" + target, "wasm-session", BackendTargets.defines(target));
		if (checkReuse)
			result.options = new CompileOptions({checkReuse: true});
		return result;
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;

	static function main():Void {
		for (target in ["wasm32", "wasm-gc"]) {
			var warm = compiler(target);
			expect(!(warm.backend is compiler.compilation.HashLinkBackendSession)
				&& (warm.backend is compiler.compilation.WasmBackendSession),
				'$target: the session backend is not the Wasm one');
			warm.update("Main.hx", initial);
			var first = warm.compile("Main");
			var phases = [for (phase in first.metrics.allocationPhases) phase.name];
			expect(phases.indexOf("wasm-module") >= 0 && phases.indexOf("backend-assembly") < 0
				&& phases.indexOf("patch") < 0,
				'$target: a Wasm build ran HashLink assembly (phases ${phases.join(",")})');
			expect(first.metrics.backendLoweringMs == 0 && first.metrics.linkedFunctions == 0,
				'$target: a Wasm build reports HashLink lowering');
			first.artifact.wasm();

			warm.update("Main.hx", edited);
			var secondBytes = warm.compile("Main").artifact.wasm().bytes;
			var checked = compiler(target, true);
			checked.update("Main.hx", initial);
			checked.compile("Main");
			checked.update("Main.hx", edited);
			var checkedBytes = checked.compile("Main").artifact.wasm().bytes;
			var cold = compiler(target);
			cold.update("Main.hx", edited);
			expect(cold.compile("Main").artifact.wasm().bytes.compare(checkedBytes) == 0,
				'$target: a warm edit checking its reuse built another module than a cold build');

			// Equal pipeline inputs reuse the IR, and the module built from it. Registering an empty root makes the session build
			// rather than return its last result, and changes no module.
			FileSystem.createDirectory("out/wasm-session-empty-root");
			warm.addSourceRoot("out/wasm-session-empty-root");
			var third = warm.compile("Main");
			expect(third.metrics.reuse == "ir+module",
				'$target: an unchanged program was not reused (${third.metrics.reuse})');
			expect(third.artifact.wasm().bytes == secondBytes, '$target: a reused build built its module again');

			// A build the backend rejects leaves the session as the last successful build left it.
			warm.update("Main.hx", initial);
			warm.backendOptions = {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true,
				developmentMetadata: false,
				memoryBase: 4
			};
			var rejected = false;
			try
				warm.compile("Main")
			catch (error:Dynamic)
				rejected = Std.string(error).contains("8-byte-aligned");
			expect(rejected, '$target: a misaligned memory base was not rejected by the Wasm backend');
			warm.backendOptions = null;
			warm.update("Main.hx", edited);
			var recovered = warm.compile("Main");
			expect(recovered.metrics.reuse == "ir+module" && recovered.artifact.wasm().bytes == secondBytes,
				'$target: the failed build did not roll the Wasm session back (${recovered.metrics.reuse})');
			Sys.println('PASS: Wasm session backend builds, reuses and rolls back $target modules');
		}
		sessionRebuilds();
	}

	/**
	 * A compile session (the compile server's) builds a Wasm module again after an edit, as it does a HashLink one: checking its
	 * reuse, the module a cold build makes.
	 */
	static function sessionRebuilds():Void {
		var directory = (Sys.getEnv("TMPDIR") == null ? "out" : Sys.getEnv("TMPDIR")) + "/wasm-backend-session";
		if (!FileSystem.exists(directory))
			FileSystem.createDirectory(directory);
		var source = directory + "/Main.hx", output = directory + "/main.wasm";
		for (target in ["wasm32", "wasm-gc"]) {
			var request = CompilerArguments.parse([
				"--target=" + target,
				"--entry=Main",
				"--root=" + directory,
				"--output=" + output,
				"--check-reuse",
				source
			]);
			var session = new CompilerSession();
			File.saveContent(source, initial);
			CompilerDriver.compile(request, null, session);
			File.saveContent(source, edited);
			CompilerDriver.compile(request, null, session);
			var warmBytes = File.getBytes(output);
			CompilerDriver.compile(request, null, new CompilerSession());
			expect(File.getBytes(output).compare(warmBytes) == 0,
				'$target: a warm session build differs from a cold one');
			Sys.println('PASS: a compile session rebuilds $target after an edit');
		}
	}
}
