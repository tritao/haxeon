import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.ValueText;
import std.process.Environment;

using compiler.compilation.BackendArtifacts;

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
			HostFiles.createDirectory("out/wasm-session-empty-root");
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
				rejected = ValueText.of(error).contains("8-byte-aligned");
			expect(rejected, '$target: a misaligned memory base was not rejected by the Wasm backend');
			warm.backendOptions = null;
			warm.update("Main.hx", edited);
			var recovered = warm.compile("Main");
			expect(recovered.metrics.reuse == "ir+module" && recovered.artifact.wasm().bytes == secondBytes,
				'$target: the failed build did not roll the Wasm session back (${recovered.metrics.reuse})');
			println('PASS: Wasm session backend builds, reuses and rolls back $target modules');
		}
		sessionRebuilds();
	}

	/**
	 * A compile session (the compile server's) builds a Wasm module again after an edit, as it does a HashLink one: checking its
	 * reuse, the module a cold build makes.
	 */
	static function sessionRebuilds():Void {
		var directory = (Environment.variable("TMPDIR") == null
			? "out" : Environment.variable("TMPDIR")) + "/wasm-backend-session";
		if (!HostFiles.exists(directory))
			HostFiles.createDirectory(directory);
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
			HostFiles.writeText(source, initial);
			CompilerDriver.compile(request, null, session);
			HostFiles.writeText(source, edited);
			CompilerDriver.compile(request, null, session);
			var warmBytes = HostFiles.readBytes(output);
			CompilerDriver.compile(request, null, new CompilerSession());
			expect(HostFiles.readBytes(output).compare(warmBytes) == 0,
				'$target: a warm session build differs from a cold one');
			println('PASS: a compile session rebuilds $target after an edit');
		}
		nonNullArgumentWarmEdit();
	}

	/**
	 * An edit that turns a callee's previously non-null argument nullable invalidates cached Wasm units for that callee
	 * (`WasmUnitCache` digests `IrNonNullFields`), keeping `--check-reuse` identical to a cold build.
	 */
	static function nonNullArgumentWarmEdit():Void {
		var before = 'class Box { public var n:Int; public function new(n:Int) this.n = n; }\n'
			+ 'function read(b:Null<Box>):Int return b == null ? 0 : b.n;\n'
			+ 'function use(b:Null<Box>):Int { var x = b != null ? b.n : 0; return x + read(b); }\n'
			+ 'function main():Int return use(new Box(21));';
		var after = 'class Box { public var n:Int; public function new(n:Int) this.n = n; }\n'
			+ 'function read(b:Null<Box>):Int return b == null ? 0 : b.n;\n'
			+ 'function use(b:Null<Box>):Int { var x = b != null ? b.n : 0; return x + read(b); }\n'
			+ 'function main():Int return use(null) + use(new Box(21));';
		for (target in ["wasm32", "wasm-gc"]) {
			var checked = compiler(target, true);
			checked.update("Main.hx", before);
			checked.compile("Main");
			checked.update("Main.hx", after);
			var warmBytes = checked.compile("Main").artifact.wasm().bytes;
			var cold = compiler(target);
			cold.update("Main.hx", after);
			expect(cold.compile("Main").artifact.wasm().bytes.compare(warmBytes) == 0,
				'$target: warm edit flipping non-null argument differed from cold build');
		}
		println("PASS: Wasm unit cache invalidates when inferred non-null arguments change");
		devWarmEditReuse();
	}

	/**
	 * A development-mode warm edit reuses cached Wasm units and `WasmTargetCache` memos across both `wasm32` and `wasm-gc`
	 * without decoding untouched cached bodies, matching a cold development build byte-for-byte both normally and under
	 * `--check-reuse` (including when string literal ids shift).
	 */
	static function devWarmEditReuse():Void {
		var baseHelper = 'class Helper {\n'
			+ '\tpublic static function apply(x:Null<Int>, f:Int->Int):Int return x == null ? 0 : f(x);\n'
			+ '\tpublic static function label(n:Int):String return n > 0 ? "alpha" : "beta";\n'
			+ '}';
		var baseLeaf = 'class Leaf {\n'
			+ '\tpublic static function compute(n:Int):Int return Helper.apply(n, v -> v + 1);\n'
			+ '\tpublic static function tag():String return "gamma";\n'
			+ '}';
		var editedLeaf = 'class Leaf {\n'
			+ '\tpublic static function compute(n:Int):Int return Helper.apply(n, v -> v + 2);\n'
			+ '\tpublic static function tag():String return "gamma";\n'
			+ '}';
		var shiftedLeaf = 'class Leaf {\n'
			+ '\tpublic static function compute(n:Int):Int return Helper.apply(n, v -> v + 2);\n'
			+ '\tpublic static function tag():String return "delta";\n'
			+ '}';
		var mainSource =
			'function main():Int return Leaf.compute(20) + Helper.label(1).byteLength() + Leaf.tag().byteLength();';
		function devCompiler(target:String, checkReuse:Bool = false):Compiler {
			var result = new Compiler("stdlib");
			result.livePatching = false;
			result.developmentMetadata = true;
			result.configure("wasm-dev-reuse-" + target, "wasm-dev-reuse", BackendTargets.defines(target));
			if (checkReuse)
				result.options = new CompileOptions({checkReuse: true});
			return result;
		}
		for (target in ["wasm32", "wasm-gc"]) {
			var warm = devCompiler(target);
			warm.update("Helper.hx", baseHelper);
			warm.update("Leaf.hx", baseLeaf);
			warm.update("Main.hx", mainSource);
			warm.compile("Main");

			warm.update("Leaf.hx", editedLeaf);
			var bodyRes = warm.compile("Main");
			expect(bodyRes.metrics.linkedFunctions > 0, '$target dev body edit reused no units');
			var coldBody = devCompiler(target);
			coldBody.update("Helper.hx", baseHelper);
			coldBody.update("Leaf.hx", editedLeaf);
			coldBody.update("Main.hx", mainSource);
			var coldBodyBytes = coldBody.compile("Main").artifact.wasm().bytes;
			expect(bodyRes.artifact.wasm().bytes.compare(coldBodyBytes) == 0,
				'$target dev body edit differed from cold build');

			warm.update("Leaf.hx", shiftedLeaf);
			var shiftedRes = warm.compile("Main");
			expect(shiftedRes.metrics.linkedFunctions > 0, '$target dev literal-shift edit reused no units');
			var coldShifted = devCompiler(target);
			coldShifted.update("Helper.hx", baseHelper);
			coldShifted.update("Leaf.hx", shiftedLeaf);
			coldShifted.update("Main.hx", mainSource);
			var coldShiftedBytes = coldShifted.compile("Main").artifact.wasm().bytes;
			expect(shiftedRes.artifact.wasm().bytes.compare(coldShiftedBytes) == 0,
				'$target dev literal-shift edit differed from cold build');

			var checked = devCompiler(target, true);
			checked.update("Helper.hx", baseHelper);
			checked.update("Leaf.hx", baseLeaf);
			checked.update("Main.hx", mainSource);
			checked.compile("Main");
			checked.update("Leaf.hx", editedLeaf);
			var checkedBytes = checked.compile("Main").artifact.wasm().bytes;
			expect(checkedBytes.compare(coldBodyBytes) == 0,
				'$target dev body edit under --check-reuse differed from cold build');
			println('PASS: Wasm dev warm edit reuse and --check-reuse match cold on $target (reused ${bodyRes.metrics.linkedFunctions})');
		}
	}
}
