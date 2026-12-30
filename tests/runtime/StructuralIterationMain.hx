using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import std.code.LoadedModule;

class StructuralIterationMain {
	static function main():Void {
		var source = HostFiles.readText("tests/programs/structural-iteration.hx");
		var collectionStart = Needed.present(source.find("class Collection"), "the Collection class"),
			functionsStart = Needed.present(source.find("function sum"), "the functions");
		var counter = source.slice(source.startIndex(), collectionStart);
		// Lowering is per target, so each Wasm target has a session of its own, edited as the HashLink one is.
		function session(target:Null<String>):Compiler {
			var compiler = new Compiler("stdlib");
			// The program iterates through Lambda's collection-generic helpers, a Haxe compatibility module.
			compiler.options = new CompileOptions({compatHaxe: true});
			if (target != null)
				compiler.configure('structural-iteration-$target', "structural-iteration", ["wasm", 'target=$target']);
			compiler.update("Lambda.hx", HostFiles.readText("stdlib/compat/Lambda.hx"));
			compiler.update("Counter.hx", counter);
			compiler.update("Collection.hx", source.slice(collectionStart, functionsStart));
			compiler.update("Main.hx", "import Counter; import Collection;\n" + source.slice(functionsStart));
			return compiler;
		}
		var compiler = session(null);
		var wasm32Session = session("wasm32"),
			wasmGcSession = session("wasm-gc");
		var wasmSessions = [Wasm32 => wasm32Session, WasmGc => wasmGcSession];
		for (incremental in [false, true]) {
			if (incremental)
				for (each in [compiler, wasm32Session, wasmGcSession])
					each.update("Counter.hx", counter.replace("return 4;", "return 5;"));
			var result = compiler.compile("Main");
			var checked = 0;
			for (fn in result.ir.functions)
				if (fn.name.contains("concreteLoop") || fn.name.contains("arrayHelper")) {
					checked++;
					for (row in fn.body.rows())
						switch fn.body.opcode(row) {
							case compiler.ir.IrOpcode.NewObject, compiler.ir.IrOpcode.IteratorNew,
								compiler.ir.IrOpcode.InstanceClosure:
								throw 'Concrete iteration allocated in ${fn.name}';
							default:
						}
				}
			if (checked < 2)
				throw "Allocation regression checks did not inspect both concrete loops: "
					+ [for (fn in result.ir.functions) fn.name].join(", ");
			for (target in [Wasm32, WasmGc]) {
				HostFiles.writeBytes(SuiteOutput.path('structural-iteration-$target-'
					+ (incremental ? "incremental" : "clean") + ".wasm"),
					new WasmBackend().compile(Needed.present(wasmSessions[target], "wasm session").compile("Main").ir, {
						target: target,
						debugNames: true
					}).bytes);
			}
			var live = LoadedModule.load(result.artifact.hashLink().hashLinkBytes().toBytes(),
				result.artifact.hashLink().runtimeIdentity).unwrap();
			var value = live.callInt(live.requireFunctionId("Main.main"));
			live.dispose();
			var expected = incremental ? 43 : 42;
			if (value != expected)
				throw 'Expected $expected, got $value (incremental=$incremental)';
		}
		for (invalid in [
			'class Bad { public function new() {} public function hasNext():Int return 1; public function next():Int return 0; } function main():Int { for (x in new Bad()) {} return 0; }',
			'class Bad { public function new() {} public function hasNext(required:Int):Bool return false; public function next():Int return 0; } function main():Int { for (x in new Bad()) {} return 0; }',
			'class Bad { public function new() {} public function hasNext():Bool return false; public function next():Void {} } function main():Int { for (x in new Bad()) {} return 0; }',
			'class Bad { public function new() {} public function iterator():Int return 0; } function main():Int { for (x in new Bad()) {} return 0; }',
			'function consume(values:Iterable<Int>):Int return 0; function main():Int return consume(["wrong"]);',
			'class Bad { public function new() {} public function hasNext():Bool return false; public function next():String return "wrong"; } function main():Int { var it:Iterator<Int> = new Bad(); return 0; }'
		]) {
			var rejected = false, invalidCompiler = new Compiler("stdlib");
			invalidCompiler.update("Main.hx", invalid);
			try
				invalidCompiler.compile("Main")
			catch (error:compiler.core.Diagnostic.CompileError) {
				if (error.diagnostic.code != "E1014" && error.diagnostic.code != "E1009"
					&& error.diagnostic.code != "E1002")
					throw error;
				rejected = true;
			}
			if (!rejected)
				throw "Malformed iteration protocol was accepted";
		}
		println("PASS: structural iteration");
	}
}
